#!/bin/bash
# Remote development: edit the code on a machine without the toolchain (a Mac), build, test, flash
# and train on the Linux build host. Every command first mirrors this checkout to its own directory
# on the build host with rsync, then runs there.
#
#   tools/remote.sh run <command…>
#       sync, then run the command in this checkout's directory on the build host; its output and
#       exit status come back as they are
#   tools/remote.sh bg <name> <command…>
#       sync, then run the command in the background there (it survives the connection), its output
#       going to a log; for long builds and training
#   tools/remote.sh log [<name> [-f]]
#       without a name, list the background jobs; with one, whether it is still running and the last
#       50 lines of its log (-f keeps following it)
#   tools/remote.sh sync
#       only sync
#   tools/remote.sh pull <path…>
#       copy files or directories of the build host's copy back to the same place here (build
#       outputs, data recorded on a board, …)
#   tools/remote.sh shell
#       log in to this checkout's directory on the build host
#   tools/remote.sh dir
#       print the build host and the directory
#   tools/remote.sh rm
#       delete this checkout's directory on the build host (when the checkout is done with)
#
# A command is handled as ssh handles it: the arguments are joined with spaces into one line for the
# build host's login shell (bash -l, which finds uv and node in ~/.local/bin), so quote a command with
# &&, pipes or $VARIABLES as a whole: tools/remote.sh run 'make -C a && make b'
#
# Build host: $REMOTE_BUILD_HOST, else `git config remote-build.host` (an ssh destination such as
#   developer@192.168.2.4; set it once with --global for every repository). It must take the ssh key
#   without a password and have rsync.
# Directory there: <root>/<repository>/<checkout>. The root is mac-sync in the ssh user's home
#   ($REMOTE_BUILD_ROOT or `git config remote-build.root` to change it), the repository is the name of
#   the main checkout's directory, and the checkout is "main" for the main checkout and the
#   directory name of a git worktree otherwise: every checkout of a repository has its own directory.
# The directory is a mirror of the checkout: after a sync it is the same as here, and what is not here
#   is deleted. Only EXCLUDES below, .git, .claude and .remote are each side's own (neither copied nor
#   deleted); build outputs live there. Never edit code in that directory.
#   No sync happens while a background job of that directory is running (it would change files the job
#   is using): wait for it, or use another checkout.
#   A new directory starts as a copy of another directory of the repository on the build host, so the
#   first sync only sends the differences.
# Submodules: a sync first initializes the ones that are not. In a git worktree they are cloned from
#   the main checkout's, without the network; what that lacks comes from their own remotes.
# Only the settings below differ between the repositories that carry this file (openmv-n6-classic,
# openmv-runtime, singtown-ai-trainer); change the rest in all of them.
set -euo pipefail

# ---- Settings of this repository ----
# Each side's own (neither copied nor deleted): the build outputs in build/ and mpy-cross's build/.
# Some submodules commit directories named build, so the name is not excluded everywhere.
EXCLUDES=(/build /lib/micropython/mpy-cross/build __pycache__)
# Run in the build host's directory after every sync (empty: nothing)
AFTER_SYNC=''
# ---- The same in every repository ----

SELF=$0
REPO=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
MAIN=$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)")
NAME=$(basename "$MAIN")
if [ "$REPO" = "$MAIN" ]; then CHECKOUT=main; else CHECKOUT=$(basename "$REPO"); fi

usage() {
	sed -n '2,/^set -euo pipefail/p' "$SELF" | sed '$d' | sed 's/^# \{0,1\}//'
	exit 2
}

CMD=${1:-}
case "$CMD" in run | bg | log | sync | pull | shell | dir | rm) shift ;; *) usage ;; esac

HOST=${REMOTE_BUILD_HOST:-$(git -C "$REPO" config --get remote-build.host || true)}
ROOT=${REMOTE_BUILD_ROOT:-$(git -C "$REPO" config --get remote-build.root || true)}
ROOT=${ROOT:-mac-sync}
ROOT=${ROOT#\~/}
DIR=$ROOT/$NAME/$CHECKOUT

if [ -z "$HOST" ]; then
	echo "No build host: git config --global remote-build.host <user@address>, or set REMOTE_BUILD_HOST" >&2
	exit 2
fi
# The directory goes into remote command lines: only characters that need no quoting, and no ..
if ! [[ $DIR =~ ^[A-Za-z0-9._/-]+$ ]] || [[ /$DIR/ == */../* ]] || [[ /$DIR/ == */./* ]]; then
	echo "The build host directory \"$DIR\" may only have letters, digits and ._/- (rename the checkout or remote-build.root)" >&2
	exit 2
fi

SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=10"

# Run a command line on the build host
remote() {
	# shellcheck disable=SC2086
	ssh $SSH_OPTS "$HOST" "$@"
}

# ssh itself fails (no connection, key refused) with 255
ssh_failed() {
	echo "Cannot reach the build host $HOST: it must take the ssh key without a password (ssh $HOST gets in without asking)" >&2
	exit 1
}

# Run one command line in this checkout's directory on the build host, in a login shell
in_dir() {
	remote "cd $DIR && exec bash -lc $(printf %q "$1")"
}

check_name() {
	if ! [[ $1 =~ ^[A-Za-z0-9._-]+$ ]]; then
		echo "A background job's name may only have letters, digits and ._-: $1" >&2
		exit 2
	fi
}

# The name in .gitmodules of the submodule at path $2 of the repository in $1
sm_name() {
	git -C "$1" config -f .gitmodules --get-regexp '^submodule\..*\.path$' |
		awk -v p="$2" '$2 == p { n = $1; sub(/^submodule\./, "", n); sub(/\.path$/, "", n); print n; exit }'
}

# Initialize the submodules of the repository in $1 that are not, then go down a level. $2 is the
# same directory in the main checkout, or empty: a submodule it has at the same path is cloned from
# there, without the network, and only when that fails (it lacks the commit) from its own remote.
# Submodules with the same URL can be at different commits, so the clone source is chosen by path.
init_level() {
	local dir=$1 mdir=$2 st path url gitdir
	[ -f "$dir/.gitmodules" ] || return 0
	# A line of `git submodule status`: the state character on the commit, the path, maybe a
	# description; "-" is not initialized
	while read -r st path _; do
		if [ "${st:0:1}" = - ]; then
			git -C "$dir" submodule init -q -- "$path" < /dev/null
			url=$(git -C "$dir" config --get "submodule.$(sm_name "$dir" "$path").url")
			gitdir=""
			if [ -n "$mdir" ] && [ -e "$mdir/$path/.git" ]; then
				gitdir=$(git -C "$mdir/$path" rev-parse --absolute-git-dir 2> /dev/null || true)
			fi
			if [ -z "$gitdir" ] || ! git -C "$dir" -c protocol.file.allow=always -c "url.$gitdir.insteadOf=$url" \
				submodule update -q -- "$path" < /dev/null 2> /dev/null; then
				git -C "$dir" submodule update -q -- "$path" < /dev/null || return 1
			fi
		fi
		init_level "$dir/$path" "${mdir:+$mdir/$path}" || return 1
	done < <(git -C "$dir" submodule status)
}

init_submodules() {
	[ -f "$REPO/.gitmodules" ] || return 0
	git -C "$REPO" submodule status --recursive | grep -q '^-' || return 0
	echo "Initializing submodules…" >&2
	local mdir=""
	[ "$REPO" = "$MAIN" ] || mdir=$MAIN
	if ! init_level "$REPO" "$mdir"; then
		echo "Not every submodule could be initialized, see the errors above" >&2
		exit 1
	fi
}

sync_repo() {
	init_submodules
	local -a ex=(--exclude=.git --exclude=.DS_Store --exclude=/.claude --exclude=/.remote)
	local e q="" rc=0
	for e in ${EXCLUDES[@]+"${EXCLUDES[@]}"}; do ex+=("--exclude=$e"); done
	for e in "${ex[@]}"; do q+=" $(printf %q "$e")"; done
	remote "command -v rsync >/dev/null || { echo 'The build host has no rsync: sudo apt install rsync there' >&2; exit 3; }
		if [ ! -d $DIR ]; then
			for s in $ROOT/$NAME/*/; do
				[ -d \"\$s\" ] || continue
				mkdir -p $DIR && rsync -a$q \"\$s\" $DIR/ && echo \"New directory: started it as a copy of \$s on the build host\" >&2
				break
			done
		fi
		mkdir -p $DIR/.remote && cd $DIR/.remote
		for p in *.pid; do
			[ -f \"\$p\" ] && kill -0 \"\$(cat \"\$p\")\" 2>/dev/null || continue
			echo \"The background job \${p%.pid} is running on the build host and a sync would change files it uses: wait for it ($SELF log \${p%.pid}) or use another checkout\" >&2
			exit 4
		done" || rc=$?
	[ $rc -eq 255 ] && ssh_failed
	[ $rc -eq 0 ] || exit $rc
	# The build host may be on Wi-Fi: try once more when the connection drops
	if ! rsync -a --delete -e "ssh $SSH_OPTS" "${ex[@]}" "$REPO/" "$HOST:$DIR/"; then
		echo "The sync failed, trying once more" >&2
		rsync -a --delete -e "ssh $SSH_OPTS" "${ex[@]}" "$REPO/" "$HOST:$DIR/"
	fi
	if [ -n "$AFTER_SYNC" ]; then in_dir "$AFTER_SYNC"; fi
}

case "$CMD" in
	run)
		[ $# -gt 0 ] || usage
		sync_repo
		rc=0
		in_dir "$*" || rc=$?
		[ $rc -eq 255 ] && ssh_failed
		exit $rc
		;;
	bg)
		[ $# -ge 2 ] || usage
		name=$1
		shift
		check_name "$name"
		sync_repo
		job="$*"
		wrapped="$job"$'\n''echo "== exit status $? ($(date "+%F %T %Z"))"'
		remote "cd $DIR && echo \"== \$(date '+%F %T %Z') started: \"$(printf %q "$job") > .remote/$name.log &&
			{ nohup setsid bash -lc $(printf %q "$wrapped") >> .remote/$name.log 2>&1 < /dev/null & echo \$! > .remote/$name.pid; }"
		echo "Started $name in the background on the build host; its log: $SELF log $name"
		;;
	log)
		if [ $# -eq 0 ]; then
			remote "cd $DIR/.remote 2>/dev/null || exit 0
				for l in *.log; do
					[ -f \"\$l\" ] || continue
					n=\${l%.log}
					if kill -0 \"\$(cat \$n.pid 2>/dev/null)\" 2>/dev/null; then s=running; else s=finished; fi
					echo \"\$n  \$s  \$(tail -n 1 \$l)\"
				done"
			exit 0
		fi
		name=$1
		check_name "$name"
		status="cd $DIR/.remote 2>/dev/null && test -f $name.log || { echo 'No background job $name' >&2; exit 4; }
			if kill -0 \"\$(cat $name.pid 2>/dev/null)\" 2>/dev/null; then echo '== running'; else echo '== finished'; fi"
		if [ "${2:-}" = -f ]; then
			exec ssh $SSH_OPTS "$HOST" "$status; exec tail -n 50 -f $name.log"
		fi
		remote "$status; tail -n 50 $name.log"
		;;
	sync) sync_repo ;;
	pull)
		[ $# -gt 0 ] || usage
		for p in "$@"; do
			p=${p%/}
			if ! [[ $p =~ ^[A-Za-z0-9._/@+-]+$ ]] || [[ /$p/ == */../* ]] || [[ $p == /* ]]; then
				echo "Give a path inside the repository, of letters, digits and ._/@+-: $p" >&2
				exit 2
			fi
			mkdir -p "$REPO/$(dirname "$p")"
			rsync -a -e "ssh $SSH_OPTS" "$HOST:$DIR/$p" "$REPO/$(dirname "$p")/"
			echo "Copied back $p"
		done
		;;
	shell) exec ssh $SSH_OPTS -t "$HOST" "cd $DIR && exec bash -l" ;;
	dir) echo "$HOST:~/$DIR" ;;
	rm)
		remote "test -d $DIR || exit 0
			for p in $DIR/.remote/*.pid; do
				[ -f \"\$p\" ] && kill -0 \"\$(cat \"\$p\")\" 2>/dev/null || continue
				echo 'A background job is still running there: wait for it first' >&2; exit 4
			done
			rm -rf $DIR && echo 'Deleted ~/$DIR on the build host'"
		;;
esac
