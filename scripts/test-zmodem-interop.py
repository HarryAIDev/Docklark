#!/usr/bin/env python3
"""Independent lrzsz interoperability tests. Local pipes only; never accesses SSH.
Set ZMODEM_PROBE and LRZSZ_BIN when the tools are not in their default locations.
"""
import hashlib
import os
from pathlib import Path
import selectors
import subprocess
import tempfile
import time
import zlib

ROOT = Path(__file__).resolve().parents[1]
PROBE = Path(os.environ.get("ZMODEM_PROBE", ROOT / ".build/debug/ZModemProbe"))
LRZSZ = Path(os.environ.get("LRZSZ_BIN", "/usr/bin"))


class CorruptOnePayloadByte:
    """Corrupt known synthetic file data, never a header or an escape delimiter.

    Match across arbitrary reads without withholding any bytes (withholding a CRC
    while the sender waits for ACK would deadlock the relay).
    """
    pattern = b"ABCDEFGHIJKLMNOP"

    def __init__(self, after_bytes=20_000):
        self.seen = 0
        self.matched = 0
        self.changed = False
        self.after_bytes = after_bytes

    def __call__(self, data):
        if self.changed:
            return data
        result = bytearray(data)
        for i, byte in enumerate(data):
            self.seen += 1
            if self.seen < self.after_bytes:
                continue
            if byte == self.pattern[self.matched]:
                self.matched += 1
            else:
                self.matched = 1 if byte == self.pattern[0] else 0
            if self.matched == len(self.pattern):
                result[i] ^= 1
                self.changed = True
                break
        return bytes(result)


class JumpServerUTF8Relay:
    """KoKo v3.10.10 switch.go's 1024-byte UTF-8 boundary buffering.

    Only synthetic local test data passes through this relay. Invalid or partial
    UTF-8 at the last 1–3 bytes is retained until a subsequent sender write, just
    as in that version of KoKo; no artificial timer flush hides the deadlock.
    """
    def __init__(self):
        self.pending = b""
        self.retained = 0

    @staticmethod
    def rune(data, index):
        first = data[index]
        width = 1 if first < 128 else (2 if 0xc2 <= first <= 0xdf else
                (3 if 0xe0 <= first <= 0xef else (4 if 0xf0 <= first <= 0xf4 else 0)))
        if not width:
            return 1, True
        try:
            value = data[index:index + width].decode("utf-8")
            return width, value == "\ufffd"
        except UnicodeDecodeError:
            return 1, True

    def __call__(self, data):
        output = bytearray()
        for start in range(0, len(data), 1024):
            chunk = data[start:start + 1024]
            if not self.pending and len(chunk) < 1024:
                output.extend(chunk)
                continue
            chunk = self.pending + chunk
            index = 0
            while index < len(chunk):
                width, error = self.rune(chunk, index)
                if error and len(chunk) - index <= 3:
                    break
                index += width
            output.extend(chunk[:index])
            self.pending = chunk[index:]
            if self.pending:
                self.retained += 1
        return bytes(output)


class RetainEOFSuffix:
    """Deterministically retain the three reported EOF suffixes until more output.

    Match known synthetic CRC32 headers across reads without buffering payload or
    partial header prefixes. This fault fixture complements the real KoKo splitter,
    whose decision to buffer depends on OS pipe read boundaries.
    """
    def __init__(self):
        self.suffixes = {}
        for size, held in [(1_133_600, 2), (6274, 2), (1719, 3)]:
            raw = bytes([11]) + size.to_bytes(4, "little")
            raw += zlib.crc32(raw).to_bytes(4, "little")
            frame = b"*\x18C" + b"".join(bytes([24, b ^ 64]) if b & 96 == 0 else bytes([b]) for b in raw)
            self.suffixes[frame[:-held]] = frame[-held:]
        self.recent = b""
        self.expected = b""
        self.held = bytearray()
        self.retained = 0

    def __call__(self, data):
        output = bytearray()
        for byte in data:
            if self.expected and len(self.held) == len(self.expected):
                output.extend(self.held)
                self.held.clear(); self.expected = b""
            if self.expected:
                self.held.append(byte)
                if self.held[-1] != self.expected[len(self.held) - 1]:
                    output.extend(self.held); self.held.clear(); self.expected = b""
                elif len(self.held) == len(self.expected):
                    self.retained += 1
                continue
            output.append(byte)
            self.recent = (self.recent + bytes([byte]))[-24:]
            for prefix, suffix in self.suffixes.items():
                if self.recent.endswith(prefix):
                    self.expected = suffix
                    self.recent = b""
                    break
        return bytes(output)


def pump(left_cmd, right_cmd, left_dir, right_dir, timeout=90, fault=None, reverse_delay=0, relay=None):
    procs = [subprocess.Popen(left_cmd, cwd=left_dir, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, bufsize=0),
             subprocess.Popen(right_cmd, cwd=right_dir, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, bufsize=0)]
    selector = selectors.DefaultSelector()
    pending = [bytearray(), bytearray()]
    errors = [bytearray(), bytearray()]
    traces = [bytearray(), bytearray()]
    start = time.monotonic()
    reading = [True, True]
    output_closed = [False, False]
    reverse_blocked_until = 0
    try:
        for i, proc in enumerate(procs):
            for stream, kind in [(proc.stdout, "out"), (proc.stderr, "err")]:
                os.set_blocking(stream.fileno(), False)
                selector.register(stream, selectors.EVENT_READ, (i, kind))
            os.set_blocking(proc.stdin.fileno(), False)
        while True:
            if time.monotonic() - start > timeout:
                raise TimeoutError(f"interop timeout; errors={errors}; traces={[x[:180] for x in traces]}")
            for i, proc in enumerate(procs):
                if (pending[i] and proc.poll() is None
                        and not (i == 0 and time.monotonic() < reverse_blocked_until)):
                    try:
                        written = os.write(proc.stdin.fileno(), pending[i][:8192])
                        del pending[i][:written]
                    except BlockingIOError:
                        pass
                    except BrokenPipeError:
                        pending[i].clear()
            # Apply backpressure rather than buffering an entire fast sender's file.
            for i, proc in enumerate(procs):
                if reading[i] and len(pending[1-i]) >= 256 * 1024:
                    selector.unregister(proc.stdout); reading[i] = False
                elif not reading[i] and not output_closed[i] and len(pending[1-i]) < 128 * 1024:
                    selector.register(proc.stdout, selectors.EVENT_READ, (i, "out")); reading[i] = True
            for key, _ in selector.select(0.001):
                i, kind = key.data
                try:
                    data = os.read(key.fileobj.fileno(), 8192)
                except BlockingIOError:
                    continue
                if not data:
                    selector.unregister(key.fileobj)
                    if kind == "out":
                        output_closed[i] = True; reading[i] = False
                elif kind == "err":
                    errors[i].extend(data[-4096:]); del errors[i][:-16384]
                else:
                    if relay is not None and i == 0:
                        data = relay(data)
                    if fault is not None and i == 0:
                        already_changed = fault.changed
                        data = fault(data)
                        if fault.changed and not already_changed:
                            # Model a buffered/high-latency bastion: keep forwarding
                            # old data while delaying the receiver's recovery request.
                            reverse_blocked_until = time.monotonic() + reverse_delay
                    pending[1-i].extend(data)
                    traces[i].extend(data[:max(0, 1024-len(traces[i]))])
                    if len(pending[1-i]) > 1024 * 1024:
                        raise RuntimeError("test relay buffer exceeded 1 MiB")
            if all(p.poll() is not None for p in procs):
                break
        codes = [p.returncode for p in procs]
        if codes != [0, 0]:
            raise AssertionError(f"exit={codes}; errors={errors}; traces={traces}")
        return errors
    finally:
        for proc in procs:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
            for stream in (proc.stdin, proc.stdout, proc.stderr):
                stream.close()
        selector.close()


def sha(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def main():
    if not PROBE.is_file() or not all((LRZSZ / x).is_file() for x in ("rz", "sz")):
        raise SystemExit("Missing test tools. Build ZModemProbe and supply LRZSZ_BIN (test-only; no automatic installation).")
    with tempfile.TemporaryDirectory(prefix="docklark-interop-") as tmp:
        base = Path(tmp)
        source = base / "source"; source.mkdir()
        names = ["empty.bin", "single.bin", "all-bytes.bin", "中文 空格.bin", "window-boundary.bin"]
        sizes = [0, 1, 256, 8193, 131073]
        for name, size in zip(names, sizes):
            (source / name).write_bytes(bytes(i % 256 for i in range(size)))
        for direction in ("upload", "download"):
            dest = base / direction; dest.mkdir()
            if direction == "upload":
                cmds = ([str(PROBE), "send", *[str(source/n) for n in names]], [str(LRZSZ/"rz"), "-E"])
            else:
                cmds = ([str(LRZSZ/"sz"), *names], [str(PROBE), "receive", str(dest)])
            errors = pump(*cmds, source, dest)
            for name in names:
                assert sha(source/name) == sha(dest/name), (direction, name)
            print(f"PASS {direction}: {len(names)} files, empty/binary/Unicode/spaces/multi-window packets, SHA-256 identical", flush=True)
        # Reproduce the reported EOF offsets through the old KoKo byte splitter.
        # The real lrzsz sender must answer our end-offset ZACK by repeating ZEOF.
        tail_names = []
        for size in [1_133_600, 6274, 1719]:
            name = f"jumpserver-{size}.bin"
            (source / name).write_bytes(bytes(i % 256 for i in range(size)))
            os.utime(source / name, (1_792_152_000, 1_792_152_000))
            tail_names.append(name)
        relay = RetainEOFSuffix()
        dest = base / "retained-eof"; dest.mkdir()
        errors = pump([str(LRZSZ/"sz"), *tail_names], [str(PROBE), "receive", str(dest)],
                      source, dest, timeout=120, relay=relay)
        assert relay.retained > 0, "relay did not retain any EOF bytes"
        for name, size in zip(tail_names, [1_133_600, 6274, 1719]):
            assert sha(source/name) == sha(dest/name), name
            assert f"TAIL_ACK offset={size}".encode() in errors[1], errors
        assert len(list(dest.iterdir())) == len(tail_names), "duplicate EOF published duplicate files"
        print("PASS retained-eof: all three reported sizes in one batch, SHA-256 identical, no duplicate saves", flush=True)
        dest = base / "jumpserver-utf8"; dest.mkdir()
        relay = JumpServerUTF8Relay()
        errors = pump([str(LRZSZ/"sz"), *tail_names], [str(PROBE), "receive", str(dest)],
                      source, dest, timeout=120, relay=relay)
        assert relay.retained > 0, "KoKo relay did not retain any bytes"
        for name in tail_names:
            assert sha(source/name) == sha(dest/name), name
        assert len(list(dest.iterdir())) == len(tail_names), "replay published duplicate files"
        print("PASS JumpServer 3.10.10 UTF-8 relay: all three reported sizes in one batch, SHA-256 identical", flush=True)
        # Optional large-file run, using the same independent peers and streaming hash.
        if "INTEROP_LARGE_BYTES" in os.environ and "INTEROP_LARGE_MIB" in os.environ:
            raise ValueError("Set only one of INTEROP_LARGE_BYTES or INTEROP_LARGE_MIB")
        large_bytes = int(os.environ.get("INTEROP_LARGE_BYTES", "0")) if "INTEROP_LARGE_BYTES" in os.environ else int(os.environ.get("INTEROP_LARGE_MIB", "0")) * 1024 * 1024
        if not 0 <= large_bytes <= 4_294_967_295:
            raise ValueError("Large-file size must be between 0 and 4,294,967,295 bytes")
        if large_bytes:
            large = source / "large.bin"
            with open(large, "wb") as stream:
                chunk = bytes(range(256)) * 4096
                for offset in range(0, large_bytes, len(chunk)):
                    stream.write(chunk[:min(len(chunk), large_bytes - offset)])
            for direction in ("upload", "download"):
                dest = base / (direction + "-large"); dest.mkdir()
                if direction == "upload":
                    cmds = ([str(PROBE), "send", str(large)], [str(LRZSZ/"rz"), "-E"])
                else:
                    cmds = ([str(LRZSZ/"sz"), "large.bin"], [str(PROBE), "receive", str(dest)])
                pump(*cmds, source, dest, timeout=max(240, large_bytes // (1024 * 1024)))
                assert sha(large) == sha(dest/"large.bin")
                print(f"PASS {direction}: {large_bytes} bytes, SHA-256 identical", flush=True)
        # Exercise recovery against an independent implementation, not just our own pair.
        damaged = source / "fault.bin"
        damaged.write_bytes(bytes(range(256)) * 8192)
        for direction in ("upload", "download-crc32", "download-crc16"):
            dest = base / (direction + "-recovery"); dest.mkdir()
            if direction == "upload":
                cmds = ([str(PROBE), "send", str(damaged)], [str(LRZSZ/"rz"), "-E"])
                probe_index = 0
            else:
                options = ["-o"] if direction.endswith("crc16") else []
                cmds = ([str(LRZSZ/"sz"), *options, "fault.bin"], [str(PROBE), "receive", str(dest)])
                probe_index = 1
            fault = CorruptOnePayloadByte()
            errors = pump(*cmds, source, dest, timeout=120, fault=fault)
            assert fault.changed, "fault injection did not reach file payload"
            assert b"RETRY offset=" in errors[probe_index], errors
            assert sha(damaged) == sha(dest / "fault.bin"), direction
            print(f"PASS {direction}: injected payload corruption, retry observed, SHA-256 identical", flush=True)
        delayed = source / "delayed.bin"
        with delayed.open("wb") as stream:
            for _ in range(8):
                stream.write(bytes(range(256)) * 4096)
        for flags, label in [([], "crc32"), (["-o"], "crc16")]:
            dest = base / ("delayed-recovery-" + label); dest.mkdir()
            fault = CorruptOnePayloadByte(after_bytes=1_500_000)
            errors = pump([str(LRZSZ/"sz"), *flags, "delayed.bin"],
                          [str(PROBE), "receive", str(dest)], source, dest,
                          timeout=120, fault=fault, reverse_delay=1.2)
            assert fault.changed and b"RETRY offset=" in errors[1], errors
            assert sha(delayed) == sha(dest/"delayed.bin")
            print(f"PASS download {label}: 8 MiB, corrupted data and 1.2s delayed recovery, SHA-256 identical", flush=True)
        # Repeat uploads: remote rz -E must preserve existing files and rename new ones.
        dest = base / "collision"; dest.mkdir(); (dest/"single.bin").write_bytes(b"original")
        pump([str(PROBE), "send", str(source/"single.bin")], [str(LRZSZ/"rz"), "-E"], source, dest)
        assert (dest/"single.bin").read_bytes() == b"original"
        assert len(list(dest.iterdir())) == 2
        print("PASS remote rz -E: original same-name file preserved", flush=True)
        # Local receiver uses atomic no-replace publication.
        dest = base / "local-collision"; dest.mkdir(); (dest/"single.bin").write_bytes(b"original")
        pump([str(LRZSZ/"sz"), "single.bin"], [str(PROBE), "receive", str(dest)], source, dest)
        assert (dest/"single.bin").read_bytes() == b"original"
        assert (dest/"single (1).bin").read_bytes() == (source/"single.bin").read_bytes()
        print("PASS local download: same-name file safely renamed", flush=True)

if __name__ == "__main__":
    main()
