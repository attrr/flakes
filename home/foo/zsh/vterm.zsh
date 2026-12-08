vterm_printf() {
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

vterm_cmd() {
	local vterm_elisp
	vterm_elisp=""
	while [ $# -gt 0 ]; do
		vterm_elisp="$vterm_elisp""$(printf '"%s" ' "$(printf "%s" "$1" | sed -e 's|\\|\\\\|g' -e 's|"|\\"|g')")"
		shift
	done
	vterm_printf "51;E$vterm_elisp"
}

vterm_prompt_end() {
	vterm_printf "51;A$(whoami)@$(hostname):$(pwd)"
}

alias ff='vterm_cmd vterm-popup-find-file'
export EDITOR="emacsclient"
alias vi="ff"
alias vim="ff"
alias nvim="ff"
# avoid inverted '%' artifact when vterm resizes during initial frame setup
unsetopt PROMPT_SP

# directory tracking
add-zsh-hook precmd vterm_prompt_end

# silent cd triggered by Emacs sidebar
vterm_silent_cd() {
	local target_file="${XDG_RUNTIME_DIR:-/tmp}/vterm-cd-$$"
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
zle -N vterm_silent_cd
bindkey -M emacs '^X^V' vterm_silent_cd
