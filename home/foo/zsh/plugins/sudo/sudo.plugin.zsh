function sudo-command-line() {
    local editors=(vi vim nvim emacs nano)
    local orig_len=${#BUFFER}
    local lead="${BUFFER%%[![:space:]]*}"
    local rest="${BUFFER#$lead}"
    local prefix=${${(zA)rest}[1]}

    if [[ $prefix == sudo ]]; then
        rest="${rest#sudo}"
        rest="${rest# }"
    elif [[ $prefix == sudoedit ]]; then
        rest="${rest#sudoedit}"
        rest="${EDITOR:-vi}${rest}"
    elif [[ -n $prefix ]] && (( $editors[(Ie)$prefix] )); then
        rest="sudoedit${rest#$prefix}"
    else
        rest="sudo ${rest}"
    fi
    BUFFER="${lead}${rest}"

    (( CURSOR += ${#BUFFER} - orig_len ))
    (( CURSOR < 0 )) && CURSOR=0

    # refresh highlight
    (( $+functions[_zsh_highlight] )) && _zsh_highlight
}
zle -N sudo-command-line
bindkey -M emacs '\e\e' sudo-command-line
