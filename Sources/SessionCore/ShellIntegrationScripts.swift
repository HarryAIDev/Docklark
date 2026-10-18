import Foundation

/// Session-only hooks. The local wrapper sources zsh after the user's startup
/// files; remote shells receive a user-selected script without editing dotfiles.
public enum ShellIntegrationScripts {
    /// One shell input line; embedded newlines must not race readline's PS2
    /// transitions while a whole script is written to a PTY in one batch.
    public static func command(zsh: Bool) -> String {
        let script = zsh ? Self.zsh : Self.bash
        let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
        let quoted = "'" + escaped.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "eval \"$(printf '%b' " + quoted + ")\""
    }
    public static let zsh = #"""
    if [[ -o interactive && -z ${_DOCKLARK_INTEGRATED:-} ]]; then
      typeset -g _DOCKLARK_INTEGRATED=1 _DOCKLARK_RUNNING=0
      _docklark_cwd() {
        local LC_ALL=C c encoded='' i host=${HOST//[^a-zA-Z0-9.:-]/}
        for ((i=1; i<=${#PWD}; i++)); do
          c=${PWD[i]}
          case $c in [a-zA-Z0-9/._~-]) encoded+=$c;; *) printf -v c '%%%02X' "'$c"; encoded+=$c;; esac
        done
        printf '\033]7;file://%s%s\007' "$host" "$encoded"
      }
      _docklark_precmd() {
        local result=$?
        if (( _DOCKLARK_RUNNING )); then printf '\033]133;D;%d\007' "$result"; fi
        _DOCKLARK_RUNNING=0
        _docklark_cwd
        return $result
      }
      _docklark_preexec() { _DOCKLARK_RUNNING=1; printf '\033]133;C\007'; }
      autoload -Uz add-zsh-hook
      add-zsh-hook precmd _docklark_precmd
      add-zsh-hook preexec _docklark_preexec
      PS1=$'%{\e]133;A\a%}'"$PS1"$'%{\e]133;B\a%}'
    fi
    """#
    public static let bash = #"""
    if [[ $- == *i* && -z ${_DOCKLARK_INTEGRATED:-} ]]; then
      _DOCKLARK_INTEGRATED=1; _DOCKLARK_RUNNING=0
      _docklark_cwd() {
        local LC_ALL=C c encoded='' i host
        host=$(command hostname); host=${host//[^a-zA-Z0-9.:-]/}
        for ((i=0; i<${#PWD}; i++)); do
          c=${PWD:i:1}
          case $c in [a-zA-Z0-9/._~-]) encoded+=$c;; *) printf -v c '%%%02X' "'$c"; encoded+=$c;; esac
        done
        printf '\033]7;file://%s%s\007' "$host" "$encoded"
      }
      _docklark_precmd() {
        local result=$?
        if (( _DOCKLARK_RUNNING )); then printf '\033]133;D;%d\007' "$result"; fi
        _DOCKLARK_RUNNING=0
        _docklark_cwd
        return $result
      }
      _docklark_preexec() {
        if [[ $_DOCKLARK_RUNNING == 0 && $BASH_COMMAND != _docklark_precmd* ]]; then
          _DOCKLARK_RUNNING=1; printf '\033]133;C\007'
        fi
      }
      # PS0 runs before a command on Bash 4.4+, without replacing DEBUG traps.
      # Preserve existing prompt hooks. An existing DEBUG trap is left alone;
      # in that case C marks must be supplied by the existing integration.
      if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
        PS0=$'\e]133;C\a'"${PS0:-}"
        _DOCKLARK_RUNNING=1
        _docklark_precmd() {
          local result=$?
          printf '\033]133;D;%d\007' "$result"
          _docklark_cwd
          return $result
        }
      elif [[ -z $(trap -p DEBUG) ]]; then trap '_docklark_preexec' DEBUG; fi
      if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == 'declare -a'* ]]; then
        PROMPT_COMMAND=(_docklark_precmd "${PROMPT_COMMAND[@]}")
      else
        PROMPT_COMMAND="_docklark_precmd${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
      fi
      PS1=$'\[\e]133;A\a\]'"$PS1"$'\[\e]133;B\a\]'
    fi
    """#
}
