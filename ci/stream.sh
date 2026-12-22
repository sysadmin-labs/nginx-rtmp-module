#!/bin/sh
#
# Publish a real stream into the module and read what comes out of it with
# tools that share no code with it.
#
# The suite in t/ never connects an RTMP client, and ci/hls.sh only sees
# that a path was registered.  Neither can tell whether a viewer gets a
# picture, whether a fragment on disk can be decoded, or whether old
# fragments ever go away.  This does: ffmpeg publishes a few seconds of
# synthetic H.264 and AAC (testsrc and sine), and ffprobe reads back
#
#   playback   a second ffmpeg plays the stream over RTMP
#   hls        the playlist and the fragments it names
#   dash       the manifest and the fragments its timeline names
#   record     the FLV file record writes
#   stat       what rtmp_stat says about the stream
#
# and the publisher is dropped and comes back, and nginx is reloaded twice
# under a running stream.
#
#     ci/stream.sh <nginx binary>
#
# STREAM_LOAD_MODULE  the .so to load, for a loadable build
# STREAM_PORT         the RTMP port, default 19935; HTTP gets the next one
# FFMPEG, FFPROBE     the two tools, default ffmpeg and ffprobe from PATH
# STREAM_VALGRIND     1 runs nginx, master and workers, under valgrind;
#                     whatever it reports fails the run
#
# WHAT IS ASSERTED, and why it is shaped this way:
#
#   A medium is "readable" when ffprobe finds an H.264 video stream and an
#   AAC audio stream in it (only the one that belongs there for a DASH
#   fragment), when no timestamp of a stream goes backwards, when no two
#   video frames lie more than 0.25 s apart, when the video runs at 20 to
#   30 frames a second (25 are published), and when the time it spans is
#   the time it is supposed to span: the length the player asked for, the
#   EXTINF the playlist gives, the d the DASH timeline gives, the time the
#   publisher was on the air.  Every one of those numbers comes from the
#   request or from the module's own description of the file, never from
#   a measurement of the module.
#
#   Consecutive fragments have to follow each other: the first video
#   timestamp of the next one sits where the previous one started plus its
#   length, within 0.15 s.  Across an EXT-X-DISCONTINUITY that is not
#   required, because there the publisher started again from zero, which
#   is what the tag is for.
#
#   Old fragments go away while the stream runs.  The cleanup runs in the
#   cache manager, keeps a fragment for two playlist lengths and comes back
#   every two playlist lengths, so a fragment is gone at most four
#   playlist lengths after it was closed.  The deadlines below are that
#   plus slack, so a slow runner does not fail them and a cleanup that
#   never runs does.
#
#   The publisher can come back.  It is killed without a goodbye, the way
#   a dropped uplink looks, and the next one under the same name has to be
#   taken (a stream left behind would answer "Already publishing").
#
# RELOAD UNDER A RUNNING STREAM.  All live state is per worker, and a
# reload replaces the workers, so the old worker keeps every RTMP
# connection it has and the new one starts with none.  That is nginx's
# model and not something this module can change; what it means is
# written down here and checked, so the README cannot drift away from it:
#
#   the publisher is not dropped, its stream keeps being written to disk
#   by the old worker, and it runs to its end;
#   rtmp_stat, now answered by the new worker, does not list it, and a
#   player that connects after the reload gets nothing;
#   the old worker stays until its last RTMP client has gone, which a
#   player that sits on the stream can make for ever.
#
#   Those three are limitations, and the checks for them say so when they
#   fail: the day one of them stops being true, the README is wrong.
#
#   worker_shutdown_timeout is nginx's answer to the last one, and it has
#   to reach RTMP connections: after the timeout the old worker closes
#   them and exits, the publisher reconnects and lands in the new worker.
#   That is required, not documented.

set -eu

NGINX=${1:?path to the nginx binary missing}
SRC=$(cd "$(dirname "$0")/.." && pwd)
WORK=${CI_WORK:-$SRC/ci-work}/stream
PORT=${STREAM_PORT:-19935}
HTTP=$((PORT + 1))
FFMPEG=${FFMPEG:-ffmpeg}
FFPROBE=${FFPROBE:-ffprobe}

URL=rtmp://127.0.0.1:$PORT/live/test

# hls_fragment and dash_fragment, and the two playlist lengths, in seconds.
# Short on purpose: the cleanup deadlines are multiples of the playlist
# length, and they decide how long this runs.
FRAG=1
PLAYLEN=3
# worker_shutdown_timeout for the last phase, in seconds
SHUTDOWN=3

VALGRIND=
[ "${STREAM_VALGRIND:-0}" = 1 ] && VALGRIND=valgrind

for tool in curl timeout "$FFMPEG" "$FFPROBE" $VALGRIND; do
	command -v "$tool" > /dev/null 2>&1 || {
		echo "ci/stream.sh: $tool is needed" >&2
		exit 2
	}
done

# Asked for by name: a build without either encoder would otherwise fail
# somewhere in the middle with a message about the stream.
encoders=$("$FFMPEG" -hide_banner -encoders 2> /dev/null)
for enc in libx264 aac; do
	echo "$encoders" | grep -q " $enc " || {
		echo "ci/stream.sh: $FFMPEG has no $enc encoder" >&2
		exit 2
	}
done

rm -rf "$WORK"
HLS=$WORK/hls
DASH=$WORK/dash
REC=$WORK/rec
OUT=$WORK/out
LOG=$WORK/logs/error.log
mkdir -p "$WORK/conf" "$WORK/logs" "$HLS" "$DASH" "$REC" "$OUT"

ngx_user=
if [ "$(id -u)" = 0 ]; then
	ngx_user="user root $(id -gn);"
fi

ngx_load=
if [ -n "${STREAM_LOAD_MODULE:-}" ]; then
	ngx_load="load_module $STREAM_LOAD_MODULE;"
fi

# The suite runs nginx with master_process off, so under valgrind it never
# sees a worker that is reloaded or shut down, nor the cache manager that
# runs the cleanup.  This does, and with --quiet a clean process leaves an
# empty log behind.
ngx() {
	if [ -n "$VALGRIND" ]; then
		valgrind --quiet --log-file="$WORK/logs/valgrind.%p" \
			--suppressions="$SRC/valgrind.suppress" \
			--leak-check=full --show-leak-kinds=definite,indirect \
			--errors-for-leak-kinds=definite,indirect \
			"$NGINX" "$@"
	else
		"$NGINX" "$@"
	fi
}

# One worker: live state is per worker, and with more than one a player
# lands in whichever worker accepted it, which is not a property of the
# module but of the accept queue.
write_conf() {
	cat > "$WORK/conf/nginx.conf" <<EOF
$ngx_load
$ngx_user
worker_processes 1;
$1
error_log $LOG info;
pid $WORK/logs/nginx.pid;
events { worker_connections 64; }
rtmp {
    server {
        listen 127.0.0.1:$PORT;

        application live {
            live on;

            hls on;
            hls_path $HLS;
            hls_fragment ${FRAG}s;
            hls_playlist_length ${PLAYLEN}s;

            dash on;
            dash_path $DASH;
            dash_fragment ${FRAG}s;
            dash_playlist_length ${PLAYLEN}s;

            record all;
            record_path $REC;
            record_unique on;
        }
    }
}
http {
    access_log off;
    server {
        listen 127.0.0.1:$HTTP;
        location /stat { rtmp_stat all; }
    }
}
EOF
}

# On stdout like everything else, so that a failure stands under the
# heading it belongs to.
fail=0
note() {
	echo "  FAIL: $1"
	fail=1
}

nap() {
	sleep 0.2 2> /dev/null || sleep 1
}

# await <seconds> <command...>
#
# The helpers have no local variables in sh, so theirs carry a prefix of
# their own: a caller's loop variable must survive the call.
await() {
	_await_n=$(($1 * 5))
	shift
	_await_i=0
	while [ "$_await_i" -lt "$_await_n" ]; do
		"$@" && return 0
		_await_i=$((_await_i + 1))
		nap
	done
	return 1
}

# Everything started here, so that the exit takes it down again.
CHILDREN=

stop() {
	for p in $CHILDREN; do
		kill -9 "$p" 2> /dev/null || true
	done
	[ -s "$WORK/logs/nginx.pid" ] && kill "$(cat "$WORK/logs/nginx.pid")" 2> /dev/null
	return 0
}
trap stop EXIT

# publish <seconds> <name of the log>; the pid lands in PUB
publish() {
	"$FFMPEG" -nostdin -hide_banner -loglevel error -re \
		-f lavfi -i "testsrc=size=320x240:rate=25" \
		-f lavfi -i "sine=frequency=1000:sample_rate=44100" \
		-t "$1" \
		-c:v libx264 -preset ultrafast -tune zerolatency -g 25 \
		-pix_fmt yuv420p -c:a aac -b:a 64k \
		-f flv "$URL" 2> "$OUT/$2.log" &
	PUB=$!
	CHILDREN="$CHILDREN $PUB"
}

# A player that stays on the stream and keeps nothing; the pid lands in
# PLAYER.
sit() {
	"$FFMPEG" -nostdin -hide_banner -loglevel error -i "$URL" \
		-c copy -f null - 2> "$OUT/$1.log" &
	PLAYER=$!
	CHILDREN="$CHILDREN $PLAYER"
}

running() {
	kill -0 "$1" 2> /dev/null
}

gone() {
	! kill -0 "$1" 2> /dev/null
}

absent() {
	[ ! -e "$1" ]
}

# the <stream> element for "test", on one line; rtmp_stat ends its lines
# with CR LF
stat_stream() {
	curl -s --max-time 5 "http://127.0.0.1:$HTTP/stat" | tr -d '\r\n' |
		awk '{
			n = split($0, part, "</stream>")
			for (i = 1; i <= n; i++)
				if (index(part[i], "<stream><name>test</name>")) {
					print part[i]
					exit
				}
		}'
}

publishing() {
	stat_stream | grep -q '<publishing/>'
}

# stat_says <text>: the stream element carries it
stat_says() {
	stat_stream | grep -qF "$1"
}

not_publishing() {
	! publishing
}

# the id rtmp_stat gives the publishing client
publisher_id() {
	stat_stream | awk '{
		n = split($0, c, "</client>")
		for (i = 1; i <= n; i++)
			if (index(c[i], "<publishing/>") &&
			    match(c[i], /<client><id>[0-9]+<\/id>/)) {
				print substr(c[i], RSTART + 12, RLENGTH - 17)
				exit
			}
	}'
}

clients() {
	stat_stream | sed -n 's/.*<nclients>\([0-9]*\)<\/nclients>.*/\1/p'
}

two_clients() {
	[ "$(clients)" = 2 ]
}

# the highest fragment number on disk, -1 for none
last_fragment() {
	m=-1
	for f in "$HLS"/test-*.ts; do
		[ -e "$f" ] || continue
		n=${f##*/test-}
		n=${n%.ts}
		[ "$n" -gt "$m" ] && m=$n
	done
	echo "$m"
}

fragment_beyond() {
	[ "$(last_fragment)" -gt "$1" ]
}

# What the error log says about worker pids.  Taken from the log rather
# than from process titles, which valgrind or a wrapper would hide.
workers() {
	for p in $(sed -n 's/.*start worker process \([0-9]*\).*/\1/p' "$LOG"); do
		running "$p" && echo "$p"
	done
	return 0
}

# a worker is running that is not in the list given
fresh_worker() {
	for p in $(workers); do
		case " $* " in
		*" $p "*) ;;
		*) return 0 ;;
		esac
	done
	return 1
}

all_gone() {
	for p in "$@"; do
		running "$p" && return 1
	done
	return 0
}


# check <file> <label> <va|v|a> <shortest span> <longest span>
#
# Leaves the first and the last video and audio timestamp in V_FIRST,
# V_LAST, A_FIRST and A_LAST.
check() {
	f=$1
	label=$2
	want=$3
	lo=$4
	hi=$5
	V_FIRST=
	V_LAST=
	A_FIRST=
	A_LAST=

	if ! streams=$("$FFPROBE" -v error \
			-show_entries stream=codec_type,codec_name \
			-of compact=p=0 "$f" 2>&1 < /dev/null); then
		note "$label: ffprobe cannot read it: $streams"
		return 0
	fi

	packets=$("$FFPROBE" -v error -show_entries packet=codec_type,dts_time \
			-of csv=p=0 "$f" 2> /dev/null < /dev/null |
		awk -F, '$2 != "N/A" && $2 != "" {
			t = $1; v = $2 + 0; n[t]++
			if (t in last) {
				if (v < last[t]) back[t]++
				if (v - last[t] > gap[t]) gap[t] = v - last[t]
			} else {
				first[t] = v
			}
			last[t] = v
		}
		END {
			for (t in n)
				printf "%s %d %.3f %.3f %d %.3f\n",
				    t, n[t], first[t], last[t], back[t] + 0, gap[t] + 0
		}')

	said=
	for type in video audio; do
		case $type in
		video) codec=h264; [ "${want#*v}" != "$want" ] || continue ;;
		audio) codec=aac; [ "${want#*a}" != "$want" ] || continue ;;
		esac

		if ! echo "$streams" | grep "codec_type=$type" |
				grep -q "codec_name=$codec"; then
			note "$label: no $codec $type stream in it: $(echo "$streams" | tr '\n' ' ')"
			continue
		fi

		line=$(echo "$packets" | grep "^$type " || true)
		if [ -z "$line" ]; then
			note "$label: no $type packets in it"
			continue
		fi
		# shellcheck disable=SC2086  # six words: type count first last back gap
		set -- $line
		n=$2 first=$3 last=$4 back=$5 gap=$6
		span=$(awk -v a="$first" -v b="$last" 'BEGIN { printf "%.3f", b - a }')

		[ "$back" = 0 ] ||
			note "$label: $back $type timestamps go backwards"

		awk -v s="$span" -v l="$lo" -v h="$hi" \
			'BEGIN { exit !(s >= l && s <= h) }' ||
			note "$label: $type spans $span s, expected $lo to $hi s"

		if [ "$type" = video ]; then
			V_FIRST=$first
			V_LAST=$last
			awk -v g="$gap" 'BEGIN { exit !(g <= 0.25) }' ||
				note "$label: two video frames lie $gap s apart"
			awk -v n="$n" -v s="$span" \
				'BEGIN { exit !(s > 0 && (n - 1) / s >= 20 && (n - 1) / s <= 30) }' ||
				note "$label: $n video frames in $span s"
		else
			A_FIRST=$first
			A_LAST=$last
		fi
		said="$said, $type $span s from $first"
	done
	echo "  $label${said#,}"
}

# near <a> <b> <tolerance>
near() {
	awk -v a="$1" -v b="$2" -v t="$3" \
		'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d <= t) }'
}

# Play the stream for three seconds and look at what arrived.
#
# The three seconds are counted from the first packet of either kind, and
# a player that joins a live stream gets its first video frame when the
# next one comes, so the video alone may be shorter; together they have to
# fill the three seconds.
play() {
	f=$OUT/$1.flv
	if ! timeout 30 "$FFMPEG" -nostdin -hide_banner -loglevel error \
			-rw_timeout 10000000 -i "$URL" -t 3 -c copy -y "$f" \
			2> "$OUT/$1.log"; then
		note "$1: the player got nothing: $(head -3 "$OUT/$1.log")"
		return 0
	fi
	check "$f" "$1" va 1.5 3.4
	[ -n "$V_FIRST" ] && [ -n "$A_FIRST" ] || return 0
	whole=$(awk -v vf="$V_FIRST" -v vl="$V_LAST" -v af="$A_FIRST" -v al="$A_LAST" \
		'BEGIN { f = vf < af ? vf : af; l = vl > al ? vl : al; printf "%.3f", l - f }')
	awk -v w="$whole" 'BEGIN { exit !(w >= 2.4 && w <= 3.4) }' ||
		note "$1: video and audio together span $whole s, expected 2.4 to 3.4 s"
}

# hls_snap <label> [fragment...]
#
# Copies the playlist into out/<label>, and every fragment it names right
# after it, so that the copies are what was there together.  Succeeds once
# the playlist names every fragment given, so that it can be awaited.
hls_snap() {
	_snap=$OUT/$1
	shift
	rm -rf "$_snap"
	mkdir -p "$_snap"
	cp "$HLS/test.m3u8" "$_snap/" 2> /dev/null || return 1
	for _name in "$@"; do
		grep -qx "$_name" "$_snap/test.m3u8" || return 1
	done
	for _name in $(grep -v '^#' "$_snap/test.m3u8"); do
		cp "$HLS/$_name" "$_snap/" 2> /dev/null ||
			echo "$_name" >> "$_snap/missing"
	done
	return 0
}

# check_hls <label> [after]
#
# Reads what hls_snap copied.  With "after", only what follows the last
# EXT-X-DISCONTINUITY is read, and there has to be one.
check_hls() {
	snap=$OUT/$1
	[ -e "$snap/test.m3u8" ] || {
		note "$1: there is no playlist"
		return 0
	}
	if [ -e "$snap/missing" ]; then
		for name in $(cat "$snap/missing"); do
			note "$1: the playlist names $name, which is not on disk"
		done
	fi
	awk '/^#EXTINF:/ { sub(/^#EXTINF:/, ""); sub(/,.*/, ""); d = $0; next }
	     /^#EXT-X-DISCONTINUITY/ { print "- -"; next }
	     /^[^#]/ && NF { print d, $0 }' "$snap/test.m3u8" > "$snap/entries"

	if [ "${2:-}" = after ]; then
		if ! grep -q '^- -$' "$snap/entries"; then
			note "$1: no EXT-X-DISCONTINUITY after the publisher came back"
			return 0
		fi
		awk '$1 == "-" { n = NR } { line[NR] = $0 }
		     END { for (i = n + 1; i <= NR; i++) print line[i] }' \
			"$snap/entries" > "$snap/read"
	else
		grep -v '^- -$' "$snap/entries" > "$snap/read" || true
	fi

	[ -s "$snap/read" ] || {
		note "$1: the playlist names no fragment"
		return 0
	}

	# the media sequence is the number of the first fragment listed
	seq=$(sed -n 's/^#EXT-X-MEDIA-SEQUENCE:\([0-9]*\).*/\1/p' "$snap/test.m3u8")
	first=$(grep -v '^- -$' "$snap/entries" | head -1 | sed 's/.*test-\([0-9]*\)\.ts$/\1/')
	[ "$seq" = "$first" ] ||
		note "$1: EXT-X-MEDIA-SEQUENCE is $seq, the first fragment is test-$first.ts"

	prev=
	prev_dur=
	while read -r dur name; do
		[ -e "$snap/$name" ] || continue
		check "$snap/$name" "$1 $name" va \
			"$(awk -v d="$dur" 'BEGIN { print d - 0.2 }')" \
			"$(awk -v d="$dur" 'BEGIN { print d + 0.1 }')"
		if [ -n "$prev" ] && [ -n "$V_FIRST" ]; then
			want=$(awk -v p="$prev" -v d="$prev_dur" 'BEGIN { print p + d }')
			near "$V_FIRST" "$want" 0.15 ||
				note "$1 $name: starts at $V_FIRST, the fragment before ends at $want"
		fi
		prev=$V_FIRST
		prev_dur=$dur
	done < "$snap/read"
}

# timeline_end <manifest>: the latest t + d in it, 0 for none
timeline_end() {
	awk '/<S t="/ {
		t = d = 0
		if (match($0, /t="[0-9]+"/)) t = substr($0, RSTART + 3, RLENGTH - 4)
		if (match($0, /d="[0-9]+"/)) d = substr($0, RSTART + 3, RLENGTH - 4)
		if (t + d > end) end = t + d
	} END { print end + 0 }' "$1" 2> /dev/null || echo 0
}

# dash_names: the t of every DASH fragment on disk
dash_names() {
	for f in "$DASH"/test-*.m4v "$DASH"/test-*.m4a; do
		[ -e "$f" ] || continue
		n=${f##*/test-}
		n=${n%.m4?}
		case $n in
		*[!0-9]*) ;;
		*) echo "$n" ;;
		esac
	done | sort -nu
}

# check_dash <label>
#
# The same for the manifest: every <S t d> of the timeline has to be a
# fragment on disk, which ffprobe reads behind its init segment, starting
# at t and lasting d.
check_dash() {
	snap=$OUT/$1
	mkdir -p "$snap"
	for f in test.mpd test-init.m4v test-init.m4a; do
		cp "$DASH/$f" "$snap/" 2> /dev/null || {
			note "$1: $f is not on disk"
			return 0
		}
	done
	awk '/media="/ { e = ($0 ~ /\.m4v"/) ? "m4v" : "m4a" }
	     /<S t="/ {
		t = d = ""
		if (match($0, /t="[0-9]+"/)) t = substr($0, RSTART + 3, RLENGTH - 4)
		if (match($0, /d="[0-9]+"/)) d = substr($0, RSTART + 3, RLENGTH - 4)
		print e, t, d
	     }' "$snap/test.mpd" > "$snap/timeline"

	for e in m4v m4a; do
		grep -q "^$e " "$snap/timeline" ||
			note "$1: the manifest has no $e timeline"
	done

	while read -r e t d; do
		cp "$DASH/test-$t.$e" "$snap/" 2> /dev/null ||
			note "$1: the manifest names test-$t.$e, which is not on disk"
	done < "$snap/timeline"

	prev_e=
	prev=
	prev_d=
	while read -r e t d; do
		[ -e "$snap/test-$t.$e" ] || continue
		cat "$snap/test-init.$e" "$snap/test-$t.$e" > "$snap/test-$t.$e.mp4"
		sec=$(awk -v d="$d" 'BEGIN { print d / 1000 }')
		case $e in
		m4v) want=v ;;
		m4a) want=a ;;
		esac
		check "$snap/test-$t.$e.mp4" "$1 test-$t.$e" $want \
			"$(awk -v s="$sec" 'BEGIN { print s - 0.2 }')" \
			"$(awk -v s="$sec" 'BEGIN { print s + 0.1 }')"
		got=$V_FIRST
		[ "$e" = m4a ] && got=$A_FIRST
		[ -n "$got" ] || continue
		near "$got" "$(awk -v t="$t" 'BEGIN { print t / 1000 }')" 0.1 ||
			note "$1 test-$t.$e: starts at $got, the manifest says $t ms"
		if [ "$prev_e" = "$e" ]; then
			near "$got" "$(awk -v p="$prev" -v d="$prev_d" 'BEGIN { print p + d }')" 0.15 ||
				note "$1 test-$t.$e: starts at $got, the fragment before ends at $prev + $prev_d"
		fi
		prev_e=$e
		prev=$got
		prev_d=$sec
	done < "$snap/timeline"
}

#
# The run.
#

write_conf ""

echo "--- the configuration is read ---"
ngx -p "$WORK" -c conf/nginx.conf -t

ngx -p "$WORK" -c conf/nginx.conf
await 10 test -s "$WORK/logs/nginx.pid" || {
	echo "nginx did not start" >&2
	exit 1
}
MASTER=$(cat "$WORK/logs/nginx.pid")

echo "--- a publisher goes on the air ---"
publish 60 first
A=$PUB
A_START=$(date +%s)
if await 15 publishing; then
	# the codec module fills the metadata in once the first frames are
	# there, which is after the publish itself
	for want in '<codec>H264</codec>' '<codec>AAC</codec>' \
			'<width>320</width>' '<height>240</height>' \
			'<sample_rate>44100</sample_rate>'; do
		await 10 stat_says "$want" ||
			note "rtmp_stat does not say $want about the stream"
	done
	A_ID=$(publisher_id)
	echo "  rtmp_stat lists it, publisher id $A_ID, H.264 320x240 and AAC 44100"
else
	note "rtmp_stat never listed the stream as publishing"
	head -5 "$OUT/first.log" >&2
	exit 1
fi

echo "--- a player gets three seconds of it ---"
play play-first

echo "--- the HLS playlist and its fragments ---"
if await 15 hls_snap hls-first test-2.ts; then
	check_hls hls-first
else
	note "the playlist never named test-2.ts"
fi

echo "--- the DASH manifest and its fragments ---"
check_dash dash-first

# The oldest fragments have to go while the stream is still on the air.
echo "--- old fragments are removed while the stream runs ---"
limit=$((4 * PLAYLEN + 2 * FRAG + 4))
for f in "$HLS/test-0.ts" "$DASH/test-0.m4v" "$DASH/test-0.m4a"; do
	if await "$limit" absent "$f"; then
		echo "  ${f##*/} is gone, $(last_fragment) is the newest HLS fragment"
	else
		note "${f##*/} is still there $limit s later"
	fi
done
running "$A" || note "the publisher stopped by itself: $(head -3 "$OUT/first.log")"

echo "--- the publisher drops off without a goodbye ---"
kill -9 "$A"
wait "$A" 2> /dev/null || true
A_END=$(date +%s)
A_LAST=$(last_fragment)
if await 10 not_publishing; then
	echo "  rtmp_stat no longer lists it, test-$A_LAST.ts was its last fragment"
else
	note "rtmp_stat still lists the stream 10 s after its publisher died"
fi

echo "--- and comes back under the same name ---"
B_LEN=8
publish "$B_LEN" second
B=$PUB
if await 15 publishing; then
	B_ID=$(publisher_id)
	if [ "$B_ID" != "$A_ID" ]; then
		echo "  taken, publisher id $B_ID"
	else
		note "rtmp_stat still names publisher $A_ID"
	fi
else
	note "the second publisher was not taken: $(head -3 "$OUT/second.log")"
fi

# The first two fragments of the new publisher, while the discontinuity in
# front of them is still in the window.
n1=test-$((A_LAST + 1)).ts
n2=test-$((A_LAST + 2)).ts
if await 15 hls_snap hls-second "$n1" "$n2"; then
	check_hls hls-second after
else
	note "the playlist never named $n1 and $n2 together"
fi
check_dash dash-second
play play-second

wait "$B" || note "the second publisher failed: $(head -3 "$OUT/second.log")"
echo "  it ran its $B_LEN s to the end"

echo "--- record kept both of them ---"
# record closes the file when the session goes; wait for that rather than
# for a time
await 10 not_publishing || true
set --
for f in "$REC"/test-*.flv; do
	[ -e "$f" ] && set -- "$@" "$f"
done
if [ "$#" -ne 2 ]; then
	note "expected two recordings, there are $#: $*"
else
	# record_unique appends the time in seconds, so the names sort by
	# start, and the two publishers were seconds apart
	a_run=$((A_END - A_START))
	ra=$1
	rb=$2
	check "$ra" "record ${ra##*/}" va "$((a_run - 3))" "$((a_run + 1)).2"
	check "$rb" "record ${rb##*/}" va "$((B_LEN - 2))" "$B_LEN.2"
fi

# DASH names a fragment by its timestamp, and a publisher that comes back
# starts its timestamps from zero again.  Two runs of four seconds, one
# right behind the other: every fragment of the first is younger than the
# two playlist lengths the cleanup waits, so all of them are still on disk
# when the second starts, and the second must not take any of their names.
# The second run's names lie between the first t of its first manifest and
# the end of its last one.
echo "--- DASH: a short run, and another right behind it ---"
publish 4 dash-first-run
X=$PUB
wait "$X" || note "the first short publisher failed: $(head -3 "$OUT/dash-first-run.log")"
await 10 not_publishing || true
x_names=$(dash_names | tr '\n' ' ')
x_end=$(timeline_end "$DASH/test.mpd")
cp "$DASH/test.mpd" "$OUT/dash-first-run.mpd" 2> /dev/null || true

publish 4 dash-second-run
Y=$PUB
rewritten() {
	! cmp -s "$DASH/test.mpd" "$OUT/dash-first-run.mpd"
}
if await 10 rewritten; then
	cp "$DASH/test.mpd" "$OUT/dash-second-run-first.mpd"
	y_first=$(awk '/<S t="/ { if (match($0, /t="[0-9]+"/)) { print substr($0, RSTART + 3, RLENGTH - 4); exit } }' \
		"$OUT/dash-second-run-first.mpd")
else
	y_first=
	note "the second short run never wrote a manifest"
fi
wait "$Y" || note "the second short publisher failed: $(head -3 "$OUT/dash-second-run.log")"
await 10 not_publishing || true
y_end=$(timeline_end "$DASH/test.mpd")
if [ -n "$y_first" ]; then
	taken=
	for t in $x_names; do
		[ "$t" -ge "$y_first" ] && [ "$t" -lt "$y_end" ] && taken="$taken $t"
	done
	if [ -n "$taken" ]; then
		note "the second run, $y_first to $y_end ms, wrote over fragments the first one left on disk:$taken"
	else
		echo "  the first run ended at $x_end ms, the second ran from $y_first to $y_end ms, no name written twice"
	fi
fi

echo "--- after the end, the cleanup takes everything ---"
# fragments: kept two playlist lengths, the cleanup every two; the DASH
# init segments wait for the manifest, which needs one more round
limit=$((6 * PLAYLEN + 4))
leftovers() {
	for f in "$HLS"/test* "$DASH"/test*; do
		[ -e "$f" ] && return 1
	done
	return 0
}
if await "$limit" leftovers; then
	echo "  nothing left in hls/ and dash/"
else
	note "still there $limit s after the end: $(ls "$HLS" "$DASH" | tr '\n' ' ')"
fi

#
# Reload under a running stream, the way nginx does it by default.
#

echo "--- reload while a stream runs and a player sits on it ---"
C_LEN=14
publish "$C_LEN" third
C=$PUB
await 15 publishing || note "the third publisher was not taken: $(head -3 "$OUT/third.log")"
sit sitter-first
P1=$PLAYER
await 15 two_clients || note "rtmp_stat never counted the player"
await 10 fragment_beyond 0 || note "no HLS fragment before the reload"

OLD=$(workers)
at=$(last_fragment)
kill -HUP "$MASTER"
if await 10 fresh_worker $OLD; then
	echo "  new worker $(for p in $(workers); do case " $OLD " in *" $p "*) ;; *) echo "$p" ;; esac; done | tr '\n' ' ')replaced $OLD"
else
	note "no new worker within 10 s of the reload"
fi

# required
if await 10 fragment_beyond "$((at + 1))"; then
	echo "  the stream is still written: test-$(last_fragment).ts, test-$at.ts at the reload"
else
	note "no HLS fragment after test-$at.ts, the stream stopped at the reload"
fi
running "$C" || note "the publisher was dropped by the reload: $(head -3 "$OUT/third.log")"

# documented
if publishing; then
	note "rtmp_stat lists the stream after the reload; the README says it does not"
else
	echo "  rtmp_stat, now answered by the new worker, does not list it (documented)"
fi
# Getting nothing is only worth something if the player did arrive: an
# ffprobe that refuses an option would get nothing as well.  So the new
# worker has to have logged its play request.
plays() {
	for _p in $(workers); do
		case " $OLD " in
		*" $_p "*) ;;
		*) grep -c "^[^[]*\[info\] $_p#0: \*[0-9]* play: name='test'" "$LOG" || true ;;
		esac
	done | awk '{ n += $1 } END { print n + 0 }'
}
plays_before=$(plays)
if timeout 20 "$FFPROBE" -v error -rw_timeout 4000000 \
		-show_entries stream=codec_type -of csv=p=0 "$URL" \
		> "$OUT/late-player.log" 2>&1 < /dev/null; then
	note "a player that came after the reload got the stream; the README says it does not"
elif [ "$(plays)" -gt "$plays_before" ]; then
	echo "  a player that came after the reload reached the new worker and got nothing (documented)"
else
	note "the late player never reached the new worker: $(head -3 "$OUT/late-player.log")"
fi

# required
if wait "$C"; then
	echo "  the publisher ran its $C_LEN s to the end"
else
	note "the publisher did not run to its end: $(head -3 "$OUT/third.log")"
fi

# documented: the player holds the old worker
sleep 2
if all_gone $OLD; then
	note "the old worker left while a player still sat on it; the README says it stays"
else
	echo "  the old worker $OLD stays while the player sits on it (documented)"
fi
kill -9 "$P1" 2> /dev/null || true
wait "$P1" 2> /dev/null || true
if await 10 all_gone $OLD; then
	echo "  and leaves once the player has gone"
else
	note "the old worker $OLD is still there after its last client went"
fi

echo "--- a publisher after the reload reaches the new worker ---"
publish 6 fourth
D=$PUB
await 15 publishing || note "the fourth publisher was not taken: $(head -3 "$OUT/fourth.log")"
play play-fourth
wait "$D" || note "the fourth publisher failed: $(head -3 "$OUT/fourth.log")"
await 10 not_publishing || true

#
# The same with worker_shutdown_timeout, which is what an operator sets so
# that a reload cannot keep an old worker for ever.
#

echo "--- worker_shutdown_timeout ${SHUTDOWN}s ---"
write_conf "worker_shutdown_timeout ${SHUTDOWN}s;"
ngx -p "$WORK" -c conf/nginx.conf -t 2> /dev/null
OLD=$(workers)
kill -HUP "$MASTER"
await 10 fresh_worker $OLD || note "no new worker within 10 s of the reload"
await 10 all_gone $OLD || note "the idle old worker $OLD did not leave"

publish 60 fifth
E=$PUB
await 15 publishing || note "the fifth publisher was not taken: $(head -3 "$OUT/fifth.log")"
sit sitter-second
P2=$PLAYER
await 15 two_clients || note "rtmp_stat never counted the player"

OLD=$(workers)
kill -HUP "$MASTER"
reloaded=$(date +%s)
await 10 fresh_worker $OLD || note "no new worker within 10 s of the reload"

limit=$((SHUTDOWN + 5))
if await "$limit" all_gone $OLD; then
	echo "  the old worker $OLD left $(($(date +%s) - reloaded)) s after the reload"
else
	note "the old worker $OLD still runs $limit s after the reload, worker_shutdown_timeout ${SHUTDOWN}s did not reach its RTMP connections"
fi
if await 5 gone "$E"; then
	echo "  and took the publisher's connection with it"
else
	note "the publisher is still connected to the old worker"
fi
if await 5 gone "$P2"; then
	echo "  and the player's"
else
	note "the player is still connected to the old worker"
fi

echo "--- the publisher reconnects to the new worker ---"
publish 6 sixth
F=$PUB
if await 15 publishing; then
	echo "  taken, publisher id $(publisher_id)"
else
	note "the reconnecting publisher was not taken: $(head -3 "$OUT/sixth.log")"
fi
play play-sixth
wait "$F" || note "the reconnecting publisher failed: $(head -3 "$OUT/sixth.log")"

echo "--- no alert, no crit, no signal ---"
if grep -nE '\[alert\]|\[crit\]|\[emerg\]|exited on signal|AddressSanitizer|runtime error:' \
		"$LOG" > "$OUT/complaints" 2> /dev/null; then
	head -10 "$OUT/complaints" >&2
	note "the error log complains, see above"
else
	echo "  none"
fi

if [ -n "$VALGRIND" ]; then
	echo "--- valgrind ---"
	# Every process has to have ended for its report to be complete, and
	# the leak check runs at the exit, so the master is stopped the way an
	# operator stops it and waited for.
	kill -QUIT "$MASTER" 2> /dev/null || true
	await 60 gone "$MASTER" || note "nginx did not stop within 60 s"
	found=0
	for f in "$WORK"/logs/valgrind.*; do
		[ -s "$f" ] || continue
		found=1
		echo "== $f =="
		cat "$f"
	done
	if [ "$found" = 0 ]; then
		echo "  nothing, in $(find "$WORK/logs" -name 'valgrind.*' | wc -l | tr -d ' ') processes"
	else
		note "valgrind reported the above"
	fi
fi

[ "$fail" -eq 0 ]
