# create a zkbd compatible hash;
# to add other keys to this hash, see: man 5 terminfo
typeset -g -A key
key=(
    Home        "${terminfo[khome]}"
    End         "${terminfo[kend]}"
    Insert      "${terminfo[kich1]}"
    Backspace   "${terminfo[kbs]}"
    Delete      "${terminfo[kdch1]}"
    Up          "${terminfo[kcuu1]}"
    Down        "${terminfo[kcud1]}"
    Left        "${terminfo[kcub1]}"
    Right       "${terminfo[kcuf1]}"
    PageUp      "${terminfo[kpp]}"
    PageDown    "${terminfo[knp]}"
    Shift-Tab   "${terminfo[kcbt]}"
)

# setup key accordingly
[[ -n "${key[Home]}" ]]      && bindkey -- "${key[Home]}"       beginning-of-line
[[ -n "${key[End]}" ]]       && bindkey -- "${key[End]}"        end-of-line
[[ -n "${key[Insert]}" ]]    && bindkey -- "${key[Insert]}"     overwrite-mode
[[ -n "${key[Backspace]}" ]] && bindkey -- "${key[Backspace]}"  backward-delete-char
[[ -n "${key[Delete]}" ]]    && bindkey -- "${key[Delete]}"     delete-char
[[ -n "${key[Up]}" ]]        && bindkey -- "${key[Up]}"         up-line-or-history
[[ -n "${key[Down]}" ]]      && bindkey -- "${key[Down]}"       down-line-or-history
[[ -n "${key[Left]}" ]]      && bindkey -- "${key[Left]}"       backward-char
[[ -n "${key[Right]}" ]]     && bindkey -- "${key[Right]}"      forward-char
[[ -n "${key[PageUp]}" ]]    && bindkey -- "${key[PageUp]}"     history-beginning-search-backward
[[ -n "${key[PageDown]}" ]]  && bindkey -- "${key[PageDown]}"   history-beginning-search-forward
[[ -n "${key[Shift-Tab]}" ]] && bindkey -- "${key[Shift-Tab]}"  reverse-menu-complete

# Make sure the terminal is in application mode, when zle is
# active. Only then are the values from $terminfo valid.
if (( ${+terminfo[smkx]} && ${+terminfo[rmkx]} )); then
    function zle-line-init () {
        echoti smkx
    }
    function zle-line-finish () {
        echoti rmkx
    }
    zle -N zle-line-init
    zle -N zle-line-finish
fi
