alias remove_image='metaflac --dont-use-padding --remove --block-type=PICTURE,PADDING *.flac'
alias manydex='python ~/Documents/scripts/manydex/main.py'

# function
# pick a dir from the pushd stack
function p() {
	local dir
	select dir in $dirstack; do
		echo $dir
		break
	done
	[[ ! -z "$dir" ]] && cd $dir
}

sshto() {
    ssh -o "HostName=$1" "${@:2}"
}

function print-color() {
	if (($# == 1)); then
		print -P "%F{$1}██████████████████%f"
	elif (($# == 2)); then
		print -P "%F{$1}$2%f"
	fi
}
function caps-led() {
	local val=0
	[[ "$1" = "on" ]] && val=1
	local led
	for led in /sys/class/leds/*capslock(N); do
		echo "$val" | sudo tee "${led}/brightness" >/dev/null
	done
}

function falac() {
	local -a flacs=(*.flac(N))
	if ((${#flacs} > 0)); then
		local i
		for i in "${flacs[@]}"; do
			echo "$i"
			ffmpeg -i "$i" -c:a alac -c:v copy "${i%.flac}.m4a" && rm "$i"
		done
	else
		echo "${PWD}: No FLAC file found in directory, do nothing"
	fi
}

function falac-all() {
	for d in */; do
		pushd "$d" || continue
		falac
		popd
	done
}

function flac-md5diff() {
	local dir1=$1
	local dir2=$2
	local dir1_md5s=$(mediainfo "$dir1"/*.flac | grep MD5)
	local dir2_md5s=$(mediainfo "$dir2"/*.flac | grep MD5)
	diff --color <(echo $dir1_md5s) <(echo $dir2_md5s)
}