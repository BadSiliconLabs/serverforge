# anvil.zsh-theme - the Anvil prompt (installed by serverforge's anvil module)
#
#   ╭─ admin@nas01 ~/projects/site on main ●
#   ╰─❯                                              ✘ 1  14:02
#
# Forge orange for you, steel grey for the frame, red when something needs a look: a root shell,
# a failed command, uncommitted changes. Plain Unicode only, so no special font is needed.
# Works with oh-my-zsh (git_prompt_info) and without it (no git part then).

setopt prompt_subst

# root: the user name turns red so a root shell is never mistaken for yours
_anvil_user='%(!.%F{203}%B%n%b%f.%F{208}%B%n%b%f)'
# over SSH the host name is highlighted, locally it stays quiet
if [[ -n "${SSH_CONNECTION:-}" || -n "${SSH_CLIENT:-}" ]]; then
  _anvil_host='%F{214}%m%f'
else
  _anvil_host='%F{246}%m%f'
fi

ZSH_THEME_GIT_PROMPT_PREFIX=' %F{244}on%f %F{214}'
ZSH_THEME_GIT_PROMPT_SUFFIX='%f'
ZSH_THEME_GIT_PROMPT_DIRTY=' %F{203}●%f'
ZSH_THEME_GIT_PROMPT_CLEAN=' %F{114}✓%f'

# without oh-my-zsh there is no git part. (With it, git_prompt_info has to appear literally in
# PROMPT: that is how oh-my-zsh decides to compute it in the background.)
(( $+functions[git_prompt_info] )) || git_prompt_info() { :; }

PROMPT='%F{240}╭─%f ${_anvil_user}%F{244}@%f${_anvil_host} %F{252}%B%~%b%f$(git_prompt_info)%(1j. %F{244}[%j job%(2j.s.)]%f.)
%F{240}╰─%f%(?.%F{208}.%F{203})❯%f '
RPROMPT='%(?..%F{203}✘ %?%f  )%F{240}%T%f'
PROMPT2='%F{240}   %f%F{208}…%f '
