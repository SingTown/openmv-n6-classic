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
#       going to a log; for long builds and training. A name is letters, digits and ._-, starting
#       with a letter or digit
#   tools/remote.sh log [<name> [-f]]
#       without a name, list the background jobs; with one, whether it is still running and the last
#       50 lines of its log (-f keeps following it)
#   tools/remote.sh sync
#       only sync
#   tools/remote.sh pull <path…>
#       copy files or directories of the build host's copy back to the same place here (build
#       outputs, data recorded on a board, …); never .git
#   tools/remote.sh shell
#       log in to this checkout's directory on the build host
#   tools/remote.sh dir
#       print the build host and the directory
#   tools/remote.sh rm
#       delete this checkout's directory on the build host (when the checkout is done with)
#
# A command is handled as ssh handles it: the arguments are joined with spaces into one line for
# bash -l on the build host (which finds uv and node in ~/.local/bin), so quote a command with &&,
# pipes or $VARIABLES as a whole: tools/remote.sh run 'make -C a && make b'
#
# Build host: $REMOTE_BUILD_HOST, else `git config remote-build.host` (an ssh destination such as
#   developer@192.168.2.4; set it once with --global for every repository). It must take the ssh key
#   without a password and have rsync and bash.
# Directory there: <root>/<repository>/main for the main checkout and <root>/<repository>/worktrees/<id>
#   for a git worktree, <id> being its name under .git/worktrees, so every checkout has a directory of
#   its own. The root is mac-sync in the ssh user's home ($REMOTE_BUILD_ROOT or
#   `git config remote-build.root` to change it), the repository the name of the main checkout's
#   directory. A directory remembers which checkout it belongs to and refuses any other.
# The directory is a mirror of the checkout: after a sync it is the same as here, and what is not here
#   is deleted. Only EXCLUDES below, .git, .claude and .remote are each side's own (neither copied nor
#   deleted); build outputs live there. Never edit code in that directory.
#   No sync happens while a background job of that directory is running (it would change files the job
#   is using): wait for it, or use another checkout. Commands of one checkout that sync wait for each
#   other here, until the command they run there has finished.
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
# Run in the build host's directory after every sync, $REMOTE_REPO being the directory of every copy
# of this repository there (empty: nothing)
AFTER_SYNC=''
# ---- The same in every repository ----

SELF=$0
REPO=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
GITDIR=$(git -C "$REPO" rev-parse --absolute-git-dir)
MAIN=$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)")
NAME=$(basename "$MAIN")
if [ "$REPO" = "$MAIN" ]; then CHECKOUT=main; else CHECKOUT=worktrees/$(basename "$GITDIR"); fi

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

# Quote a string for any POSIX shell: the ssh account's shell reads the command line first
shq() {
	local s=${1//\'/\'\\\'\'}
	printf "'%s'" "$s"
}

# Which checkout a directory belongs to, kept in its .remote/owner
OWNER=$(shq "$REPO")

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

# Run one command line in this checkout's directory on the build host, in bash -l, with $REMOTE_REPO
# the directory that holds every copy of this repository there
in_dir() {
	remote "cd $ROOT/$NAME && REMOTE_REPO=\$PWD && export REMOTE_REPO && cd $CHECKOUT && exec bash -lc $(shq "$1")"
}

check_name() {
	if ! [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
		echo "A background job's name is letters, digits and ._-, starting with a letter or digit: $1" >&2
		exit 2
	fi
}

# One command of this checkout at a time from here to the end of what it runs on the build host, so
# that no sync changes files under another one's command or between its check and its background job
LOCK=$GITDIR/remote-sh.lock
take_lock() {
	local pid said=""
	until mkdir "$LOCK" 2> /dev/null; do
		pid=$(cat "$LOCK/pid" 2> /dev/null || true)
		if [ -n "$pid" ] && ! kill -0 "$pid" 2> /dev/null; then
			rm -rf "$LOCK"
			continue
		fi
		if [ -z "$said" ]; then
			echo "Waiting for another $SELF command of this checkout to finish…" >&2
			said=1
		fi
		sleep 1
	done
	echo $$ > "$LOCK/pid"
	trap 'rm -rf "$LOCK"' EXIT
}

# Remote shell code: fail when this directory belongs to another checkout, or a background job runs in it
GUARD="if [ -f .remote/owner ] && [ \"\$(cat .remote/owner)\" != $OWNER ]; then
		echo \"~/$DIR belongs to the checkout \$(cat .remote/owner), not to $OWNER: give this one another remote-build.root\" >&2
		exit 5
	fi
	for p in .remote/*.pid; do
		[ -f \"\$p\" ] && kill -0 \"\$(cat \"\$p\")\" 2>/dev/null || continue
		n=\${p#.remote/}
		echo \"The background job \${n%.pid} is running on the build host, and this would change files it uses: wait for it ($SELF log \${n%.pid}) or use another checkout\" >&2
		exit 4
	done"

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
	for e in "${ex[@]}"; do q+=" $(shq "$e")"; done
	remote "command -v rsync >/dev/null || { echo 'The build host has no rsync: sudo apt install rsync there' >&2; exit 3; }
		if [ ! -d $DIR ]; then
			for s in $ROOT/$NAME/main/ $ROOT/$NAME/worktrees/*/; do
				[ -d \"\$s\" ] || continue
				mkdir -p $DIR && rsync -a$q \"\$s\" $DIR/ && echo \"New directory: started it as a copy of \$s on the build host\" >&2
				break
			done
		fi
		mkdir -p $DIR/.remote && cd $DIR && $GUARD
		printf '%s\n' $OWNER > .remote/owner" || rc=$?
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
		take_lock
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
		take_lock
		sync_repo
		job="$*"
		wrapped="$job"$'\n''echo "== exit status $? ($(date "+%F %T %Z"))"'
		remote "cd $DIR && echo \"== \$(date '+%F %T %Z') started: \"$(shq "$job") > .remote/$name.log &&
			{ nohup setsid bash -lc $(shq "$wrapped") >> .remote/$name.log 2>&1 < /dev/null & echo \$! > .remote/$name.pid; }"
		echo "Started $name in the background on the build host; its log: $SELF log $name"
		;;
	log)
		if [ $# -eq 0 ]; then
			remote "cd $DIR/.remote 2>/dev/null || exit 0
				for l in *.log; do
					[ -f \"\$l\" ] || continue
					n=\${l%.log}
					if kill -0 \"\$(cat ./\$n.pid 2>/dev/null)\" 2>/dev/null; then s=running; else s=finished; fi
					echo \"\$n  \$s  \$(tail -n 1 ./\$l)\"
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
	sync)
		take_lock
		sync_repo
		;;
	pull)
		[ $# -gt 0 ] || usage
		take_lock
		for p in "$@"; do
			p=${p%/}
			if ! [[ $p =~ ^[A-Za-z0-9._/@+-]+$ ]] || [[ /$p/ == */../* ]] || [[ /$p/ == */.git/* ]] || [[ $p == /* ]]; then
				echo "Give a path inside the repository, of letters, digits and ._/@+-, not in .git: $p" >&2
				exit 2
			fi
			mkdir -p "$REPO/$(dirname "$p")"
			rsync -a -e "ssh $SSH_OPTS" --exclude=.git --exclude=/.remote "$HOST:$DIR/$p" "$REPO/$(dirname "$p")/"
			echo "Copied back $p"
		done
		;;
	shell) exec ssh $SSH_OPTS -t "$HOST" "cd $DIR && exec bash -l" ;;
	dir) echo "$HOST:~/$DIR" ;;
	rm)
		take_lock
		remote "test -d $DIR || exit 0
			cd $DIR && $GUARD
			cd && rm -rf $DIR && echo 'Deleted ~/$DIR on the build host'"
		;;
esac
