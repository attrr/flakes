term_printf() {
	if [ -n "$TMUX" ] &&
		{ [ "${TERM%%-*}" = "tmux" ] ||
			[ "${TERM%%-*}" = "screen" ]; }; then
		# Tell tmux to pass the escape sequences through
		printf "\ePtmux;\e\e]%s\007\e\\" "$1"
	elif [ "${TERM%%-*}" = "screen" ]; then
		# GNU screen (screen, screen-256color, screen-256color-bce)
		printf "\eP\e]%s\007\e\\" "$1"
	else
		printf "\e]%s\e\\" "$1"
	fi
}

term_cmd() {
	local term_elisp
	term_elisp=""
	while [ $# -gt 0 ]; do
		term_elisp="$term_elisp""$(printf '"%s" ' "$(printf "%s" "$1" | sed -e 's|\\|\\\\|g' -e 's|"|\\"|g')")"
		shift
	done
	if [[ "${${INSIDE_EMACS-}%%,*}" = 'ghostel' ]]; then
		term_printf "52;e;$term_elisp"
	else
		term_printf "51;E$term_elisp"
	fi
}

term_prompt_end() {
	term_printf "51;A$(whoami)@$(hostname):$(pwd)"
}

alias ff='term_cmd +term-find-file'
alias vi="ff"
alias vim="ff"
alias nvim="ff"

man() {
	if [[ $# -eq 1 && "$1" != -* ]]; then
		term_cmd +term-man "$1"
	elif [[ $# -eq 2 && "$1" =~ ^[0-9]+$ && "$2" != -* ]]; then
		term_cmd +term-man "$1 $2"
	else
		command man "$@"
	fi
}
# avoid inverted '%' artifact when terminal resizes during initial frame setup
unsetopt PROMPT_SP

# directory tracking (ghostel auto-injects OSC 7 via ghostel-shell-integration)
if [[ "${${INSIDE_EMACS-}%%,*}" = 'vterm' ]]; then
	add-zsh-hook precmd term_prompt_end
fi

# silent cd triggered by Emacs sidebar
term_silent_cd() {
	local target_file="${XDG_RUNTIME_DIR:-/tmp}/term-cd-$$"
	if [[ -f "$target_file" ]]; then
		local dir
		dir="$(<"$target_file")"
		rm -f "$target_file"
		if [[ -d "$dir" ]]; then
			builtin cd -q "$dir"
			for fn in $precmd_functions; do "$fn"; done
			zle reset-prompt
		fi
	fi
}
zle -N term_silent_cd
bindkey -M emacs '^X^V' term_silent_cd
