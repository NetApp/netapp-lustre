#!/usr/bin/bash

set -e

LUSTRE=${LUSTRE:-$(dirname $0)/..}
. $LUSTRE/tests/test-framework.sh
init_test_env "$@"
init_logging

# bug number for skipped test:
ALWAYS_EXCEPT="$REPLAY_OST_SINGLE_EXCEPT"
# UPDATE THE COMMENT ABOVE WITH BUG NUMBERS WHEN CHANGING ALWAYS_EXCEPT!

# bug number for SLOW test:
# time in minutes:                 40 min"
[ "$SLOW" = "no" ] && EXCEPT_SLOW="5"

build_test_filter

# While we do not use OSTCOUNT=1 setup anymore,
# ost1failover_HOST is used
#ostfailover_HOST=${ostfailover_HOST:-$ost_HOST}
#failover= must be defined in OST_MKFS_OPTIONS if ostfailover_HOST != ost_HOST

require_dsh_ost || exit 0

check_and_setup_lustre
assert_DIR
rm -rf $DIR/[df][0-9]*

TDIR=$DIR/d0.${TESTSUITE}
mkdir_on_mdt0 $TDIR
$LFS setstripe $TDIR -i 0 -c 1
$LFS getstripe $TDIR

# new sequence needed for MDS < v2_15_61-226-gf00d2467fc
if (( $MDS1_VERSION < $(version_code 2.15.61.226) )); then
	force_new_seq_all
fi

test_0a() {
	zconf_umount $(hostname) $MOUNT -f
	# needs to run during initial client->OST connection
	#define OBD_FAIL_OST_ALL_REPLY_NET       0x211
	do_facet ost1 "lctl set_param fail_loc=0x80000211"
	zconf_mount $(hostname) $MOUNT && $LFS df $MOUNT || error "mount fail"
}
run_test 0a "target handle mismatch (bug 5317)"

test_0b() {
	fail ost1
	cp /etc/profile  $TDIR/$tfile
	sync
	diff /etc/profile $TDIR/$tfile
	rm -f $TDIR/$tfile
}
run_test 0b "empty replay"

test_1() {
	date > $TDIR/$tfile || error "error creating $TDIR/$tfile"
	fail ost1
	$CHECKSTAT -t file $TDIR/$tfile || error "check for file failed"
	rm -f $TDIR/$tfile
}
run_test 1 "touch"

test_2() {
	for i in $(seq 10); do
		echo "tag-$i" > $TDIR/$tfile-$i ||
			error "create $TDIR/$tfile-$i failed"
	done
	fail ost1
	for i in $(seq 10); do
		grep -q "tag-$i" $TDIR/$tfile-$i ||
			error "grep $TDIR/$tfile-$i failed"
	done
	rm -f $TDIR/$tfile-*
}
run_test 2 "|x| 10 open(O_CREAT)s"

test_3() {
	verify=$ROOT/tmp/verify-$$
	dd if=/dev/urandom bs=4096 count=1280 | tee $verify > $TDIR/$tfile &
	ddpid=$!
	sync &
	fail ost1
	wait $ddpid || error "wait for dd failed"
	cmp $verify $TDIR/$tfile || error "compare $verify $TDIR/$tfile failed"
	rm -f $verify $TDIR/$tfile
}
run_test 3 "Fail OST during write, with verification"

test_4() {
	verify=$ROOT/tmp/verify-$$
	dd if=/dev/urandom bs=4096 count=1280 | tee $verify > $TDIR/$tfile
	# invalidate cache, so that we're reading over the wire
	cancel_lru_locks osc
	cmp $verify $TDIR/$tfile &
	cmppid=$!
	fail ost1
	wait $cmppid || error "wait on cmp failed"
	rm -f $verify $TDIR/$tfile
}
run_test 4 "Fail OST during read, with verification"

iozone_bg () {
    local args=$@

    local tmppipe=$TMP/${TESTSUITE}.${TESTNAME}.pipe
    mkfifo $tmppipe

    echo "+ iozone $args"
    iozone $args > $tmppipe &

    local pid=$!

    echo "tmppipe=$tmppipe"
    echo iozone pid=$pid

    # iozone exit code is 0 even if iozone is not completed
    # need to check iozone output  on "complete"
    local iozonelog=$TMP/${TESTSUITE}.iozone.log
    rm -f $iozonelog
    cat $tmppipe | while read line ; do
        echo "$line"
        echo "$line" >>$iozonelog
    done;

    local rc=0
    wait $pid
    rc=$?
    if ! $(tail -1 $iozonelog | grep -q complete); then
        echo iozone failed!
        rc=1
    fi
    rm -f $tmppipe
    rm -f $iozonelog
    return $rc
}

test_5() {
	if [ -z "$(which iozone 2> /dev/null)" ]; then
		skip_env "iozone missing"
		return 0
	fi

	# striping is -c 1, get min of available
	local minavail=$(lctl get_param -n osc.*[oO][sS][cC][-_]*.kbytesavail |
		sort -n | head -n1)
	local size=$(( minavail * 3/4 ))
	local GB=1048576  # 1048576KB == 1GB

	if (( size > GB )); then
		size=$GB
	fi
	# no random I/O (-i 2) as it's very slow with ZFS
	local iozone_opts="-i 0 -i 1 -+d -r 4 -s $size -f $TDIR/$tfile"

	iozone_bg $iozone_opts &
	local pid=$!

	echo iozone bg pid=$pid

	sleep 8
	fail ost1
	local rc=0
	wait $pid || error "wait on iozone failed"
	rc=$?
	log "iozone rc=$rc"
	rm -f $TDIR/$tfile
	wait_delete_completed_mds
	[ $rc -eq 0 ] || error "iozone failed"
	return $rc
}
run_test 5 "Fail OST during iozone"

test_6() {
	remote_mds_nodsh && skip "remote MDS with nodsh" && return 0

	local f=$TDIR/$tfile
	sync && sleep 5 && sync  # wait for delete thread

	# wait till space is returned, following
	# (( $before > $after_dd)) test counting on that
	wait_mds_ost_sync || error "first wait_mds_ost_sync failed"
	wait_destroy_complete 10 || error "first wait_destroy_complete failed"
	sync_all_data

	local before=$(calc_osc_kbytes kbytesfree)
	dd if=/dev/urandom bs=4096 count=1280 of=$f || error "dd failed"
	$LFS getstripe $f || error "$LFS getstripe $f failed"
	local stripe_index=$(lfs getstripe -i $f)

	sync
	sleep 2 # ensure we have a fresh statfs
	sync

	#define OBD_FAIL_MDS_REINT_NET_REP       0x119
	do_facet $SINGLEMDS "lctl set_param fail_loc=0x80000119"

	wait_mds_ost_sync || error "second wait_mds_ost_sync failed"

	# retry till statfs returns useful results
	local after_dd=$(calc_osc_kbytes kbytesfree)
	local i=0
	while (( $before <= $after_dd && $i < 20 )); do
		sync
		sleep 1
		let ++i
		after_dd=$(calc_osc_kbytes kbytesfree)
	done

	log "before_free: $before after_dd_free: $after_dd took $i seconds"
	(( $before > $after_dd )) ||
		error "free grew after dd: before:$before after_dd:$after_dd"

	rm -f $f
	fail ost$((stripe_index + 1))
	wait_recovery_complete ost$((stripe_index + 1)) ||
		error "OST$((stripe_index + 1)) recovery not completed"
	$CHECKSTAT -t file $f && return 2 || true
	sync
	# let the delete happen
	wait_mds_ost_sync || error "third wait_mds_ost_sync failed"
	wait_delete_completed || error "second wait_delete_completed failed"
	local after=$(calc_osc_kbytes kbytesfree)
	log "free_before: $before free_after: $after"
	(( $before <= $after + $(fs_log_size) )) ||
		error "$before > $after + logsize $(fs_log_size)"
}
run_test 6 "Fail OST before obd_destroy"

test_7() {
	local f=$TDIR/$tfile
	sync && sleep 5 && sync	# wait for delete thread

	# wait till space is returned, following
	# (( $before > $after_dd)) test counting on that
	wait_mds_ost_sync || error "wait_mds_ost_sync failed"
	wait_destroy_complete || error "wait_destroy_complete failed"

	local before=$(calc_osc_kbytes kbytesfree)
	dd if=/dev/urandom bs=4096 count=1280 of=$f ||
		error "dd to file failed: $?"

	sync
	local after_dd=$(calc_osc_kbytes kbytesfree)
	local i=0
	while (( $before <= $after_dd && $i < 10 )); do
		sync
		sleep 1
		let ++i
		after_dd=$(calc_osc_kbytes kbytesfree)
	done

	log "before: $before after_dd: $after_dd took $i seconds"
	(( $before > $after_dd )) ||
		error "space grew after dd: before:$before after_dd:$after_dd"
	replay_barrier ost1
	rm -f $f
	fail ost1
	wait_recovery_complete ost1 || error "OST recovery not done"
	$CHECKSTAT -t file $f && return 2 || true
	sync
	# let the delete happen
	wait_mds_ost_sync || error "wait_mds_ost_sync failed"
	wait_delete_completed || error "wait_delete_completed failed"
	local after=$(calc_osc_kbytes kbytesfree)
	log "before: $before after: $after"
	(( $before <= $after + $(fs_log_size) )) ||
		 error "$before > $after + logsize $(fs_log_size)"
}
run_test 7 "Fail OST before obd_destroy"

test_8a() {
	[[ "$MDS1_VERSION" -ge $(version_code 2.3.0) ]] ||
		skip "Need MDS version at least 2.3.0"
	verify=$ROOT/tmp/verify-$$
	dd if=/dev/urandom of=$verify bs=4096 count=1280 ||
		error "Create verify file failed"
	#define OBD_FAIL_OST_DQACQ_NET 0x230
	do_facet ost1 "lctl set_param fail_loc=0x230"
	dd if=$verify of=$TDIR/$tfile bs=4096 count=1280 oflag=sync &
	ddpid=$!
	sleep $TIMEOUT  # wait for the io to become redo io
	if ! ps -p $ddpid  > /dev/null 2>&1; then
		error "redo io finished incorrectly"
	fi
	do_facet ost1 "lctl set_param fail_loc=0"
	wait $ddpid || true
	cancel_lru_locks osc
	cmp $verify $TDIR/$tfile || error "compare $verify $TDIR/$tfile failed"
	rm -f $verify $TDIR/$tfile
	message=$(dmesg | grep "redo for recoverable error -115")
	[ -z "$message" ] || error "redo error messages found in dmesg"
}
run_test 8a "Verify redo io: redo io when get -EINPROGRESS error"

test_8b() {
	[[ "$MDS1_VERSION" -ge $(version_code 2.3.0) ]] ||
		skip "Need MDS version at least 2.3.0"
	verify=$ROOT/tmp/verify-$$
	dd if=/dev/urandom of=$verify bs=4096 count=1280 ||
		error "Create verify file failed"
	#define OBD_FAIL_OST_DQACQ_NET 0x230
	do_facet ost1 "lctl set_param fail_loc=0x230"
	dd if=$verify of=$TDIR/$tfile bs=4096 count=1280 oflag=sync &
	ddpid=$!
	sleep $TIMEOUT  # wait for the io to become redo io
	fail ost1
	do_facet ost1 "lctl set_param fail_loc=0"
	wait $ddpid || error "dd did not complete"
	cancel_lru_locks osc
	cmp $verify $TDIR/$tfile || error "compare $verify $TDIR/$tfile failed"
	rm -f $verify $TDIR/$tfile
}
run_test 8b "Verify redo io: redo io should success after recovery"

test_8c() {
	[[ "$MDS1_VERSION" -ge $(version_code 2.3.0) ]] ||
		skip "Need MDS version at least 2.3.0"
	verify=$ROOT/tmp/verify-$$
	dd if=/dev/urandom of=$verify bs=4096 count=1280 ||
		error "Create verify file failed"
	#define OBD_FAIL_OST_DQACQ_NET 0x230
	do_facet ost1 "lctl set_param fail_loc=0x230"
	dd if=$verify of=$TDIR/$tfile bs=4096 count=1280 oflag=sync &
	ddpid=$!
	sleep $TIMEOUT  # wait for the io to become redo io
	ost_evict_client
	# allow recovery to complete
	sleep $((TIMEOUT + 2))
	do_facet ost1 "lctl set_param fail_loc=0"
	wait $ddpid
	cancel_lru_locks osc
	cmp $verify $TDIR/$tfile && error "compare files should fail"
	rm -f $verify $TDIR/$tfile
}
run_test 8c "Verify redo io: redo io should fail after eviction"

test_8d() {
	[[ "$MDS1_VERSION" -ge $(version_code 2.3.0) ]] ||
		skip "Need MDS version at least 2.3.0"
	#define OBD_FAIL_MDS_DQACQ_NET 0x187
	do_facet $SINGLEMDS "lctl set_param fail_loc=0x187"
	# test the non-intent create path
	mcreate $TDIR/$tfile &
	cpid=$!
	sleep $TIMEOUT
	if ! ps -p $cpid  > /dev/null 2>&1; then
		error "mknod finished incorrectly"
	fi
	do_facet $SINGLEMDS "lctl set_param fail_loc=0"
	wait $cpid || error "mcreate did not complete"
	stat $TDIR/$tfile || error "mknod failed"

	rm $TDIR/$tfile

	#define OBD_FAIL_MDS_DQACQ_NET 0x187
	do_facet $SINGLEMDS "lctl set_param fail_loc=0x187"
	# test the intent create path
	openfile -f O_RDWR:O_CREAT $TDIR/$tfile &
	cpid=$!
	sleep $TIMEOUT
	if ! ps -p $cpid > /dev/null 2>&1; then
		error "open finished incorrectly"
	fi
	do_facet $SINGLEMDS "lctl set_param fail_loc=0"
	wait $cpid || error "openfile failed"
	stat $TDIR/$tfile || error "open failed"
}
run_test 8d "Verify redo creation on -EINPROGRESS"

test_8e() {
	[[ "$MDS1_VERSION" -ge $(version_code 2.3.0) ]] ||
		skip "Need MDS version at least 2.3.0"
	sleep 1 # ensure we have a fresh statfs
	#define OBD_FAIL_OST_STATFS_EINPROGRESS 0x231
	do_facet ost1 "lctl set_param fail_loc=0x231"
	$LFS df $MOUNT &
	dfpid=$!
	sleep $TIMEOUT
	if ! ps -p $dfpid  > /dev/null 2>&1; then
		do_facet ost1 "lctl set_param fail_loc=0"
		error "df shouldn't have completed!"
	fi
}
run_test 8e "Verify that ptlrpc resends request on -EINPROGRESS"

test_9() {
	[ "$OST1_VERSION" -ge $(version_code 2.6.54) ] ||
		skip "Need OST version at least 2.6.54"
	$LFS setstripe -i 0 -c 1 $DIR/$tfile || error "setstripe failed"

	# LU-1573 - Add duplicate write to generate grants
	dd if=/dev/zero of=$DIR/$tfile count=1 bs=1M > /dev/null ||
		error "First write failed"
	replay_barrier ost1
	# do IO
	dd if=/dev/zero of=$DIR/$tfile count=1 bs=1M > /dev/null ||
		error "failed to write"
	# failover, replay and resend replayed waiting request
	#define OBD_FAIL_TGT_REPLAY_DELAY2       0x714
	do_facet ost1 $LCTL set_param fail_loc=0x00000714
	do_facet ost1 $LCTL set_param fail_val=$TIMEOUT
	fail ost1
	do_facet ost1 $LCTL set_param fail_loc=0
	do_facet ost1 "dmesg | tail -n 100" |
		sed -n '/no req deadline/,$ p' | grep -qi 'Already past' &&
		return 1
	return 0
}
run_test 9 "Verify that no req deadline happened during recovery"

test_10() {
	rm -f $TDIR/$tfile

	dd if=/dev/zero of=$TDIR/$tfile count=10 || error "dd failed"

	#define OBD_FAIL_OSC_DELAY_IO            0x414
	$LCTL set_param fail_val=60 fail_loc=0x414
	cancel_lru_locks OST0000-osc &
	sleep 2
	facet_failover ost1 || error "failover: $?"

	#define OBD_FAIL_LDLM_GRANT_CHECK        0x32a
	$LCTL set_param fail_loc=0x32a
	stat $TDIR/$tfile

	wait
}
run_test 10 "conflicting PW & PR locks on a client"

test_12a() {
	(( $OST1_VERSION >= $(version_code 2.14.57) )) ||
		skip "Need OSS version at least 2.14.57"

	remote_ost || { skip "need remote OST" && return 0; }

	local tmp=$TMP/$tdir
	local dir=$DIR/$tdir

	mkdir -p $tmp || error "can't create $tmp"
	mkdir -p $dir || error "can't create $dir"

	$LFS setstripe -c 1 -i 0 $dir

	for i in $(seq 1 10); do mkdir $dir/d$i; done

	# get client connected if was idle
	touch $dir/file1
	sync

	replay_barrier ost1

	for i in $(seq 1 10); do
		createmany -o $dir/d$i/file 500
	done

	ls -lR $dir > $tmp/ls_r_out 2>&1&
	local ls_pid=$!

	facet_failover ost1

	echo "starting wait for ls -l"
	wait $ls_pid
	grep "?\|No such file or directory" $tmp/ls_r_out &&
		error "Found file without object on OST"
	rm -rf $tmp
	rm -rf $dir
}
run_test 12a "glimpse after OST failover to a missing object"

test_12b() {
	remote_ost || { skip "need remote OST" && return 0; }

	local dir=$DIR/$tdir
	local rc

	test_mkdir -p -i 0 $dir || error "can't create $dir"

	$LFS setstripe -c 1 -i 0 $dir

	for i in $(seq 1 10); do mkdir $dir/d$i; done
	replay_barrier ost1

	for i in $(seq 1 10); do
		createmany -o $dir/d$i/file 500
	done

	#define OBD_FAIL_MDS_DELAY_DELORPHAN	 0x16e
	do_facet mds1 "$LCTL set_param fail_loc=0x16e fail_val=10" ||
		error "can't set fail_loc"
	facet_failover ost1

	dd if=/dev/zero of=$dir/d10/file499 count=1 bs=4K > /dev/null
	rc=$?
	[[ $rc -eq 0 ]] || error "dd failed: $rc"

	rm -rf $dir
}
run_test 12b "write after OST failover to a missing object"

# The tests below fail over the MDT and the OST together, as when they share
# a server. The OST loses the objects it precreated after the replay barrier,
# and the MDT recreates them only in its orphan cleanup, which runs after the
# OST and the MDT have both recovered. Each test sends one kind of request in
# that window, which OBD_FAIL_MDS_DELAY_DELORPHAN holds open, and expects the
# OST to recreate the object rather than fail the request with -ENOENT.

lost_object_check_env() {
	(( $OST1_VERSION >= $(version_code 2.17.60.1) )) ||
		skip "need OSS >= 2.17.60.1 for recreation beyond write replay"
	remote_ost || skip "need remote OST"
	remote_mds || skip "need remote MDS"
}

# lost_object_prepare <dir>: take replay barriers on mds1 and ost1 and use up
# the precreated objects committed before them, so that files created in
# <dir> afterwards get objects that the OST loses in the failover
lost_object_prepare() {
	local dir=$1

	mkdir_on_mdt0 $dir || error "can't create $dir"
	stack_trap "rm -rf $dir"
	$LFS setstripe -o 0 $dir || error "can't setstripe $dir"
	# get the client connected and holding grant: a write without grant
	# is synchronous, and gets no reply from an OST behind the barrier
	# A preceding replay barrier can leave read-only statfs cached on MDT0.
	wait_for_function --quiet \
		"dd if=/dev/zero of=$dir/file1 bs=1M count=1 conv=fsync" ||
		error "can't write $dir/file1"

	replay_barrier mds1
	# Keep ZFS's read-only barrier out of the MDT's allocation checks.
	#define OBD_FAIL_OST_STATFS_EINPROGRESS 0x231
	do_facet ost1 $LCTL set_param fail_loc=0x231 ||
		error "can't delay statfs"
	replay_barrier_nodf ost1

	createmany -o $dir/f 5000 || error "createmany failed"
}

# lost_object_failover: fail mds1 and ost1 together and return once the OST
# has recovered, with the MDT's orphan cleanup held off for 45 seconds
lost_object_failover() {
	local dump=$TMP/$tfile.dump
	local debug
	local path

	debug=$(do_facet ost1 "$LCTL get_param -n debug") ||
		error "can't get OST debug mask"
	stack_trap "do_facet ost1 $LCTL set_param debug=${debug// /+}" EXIT
	path=$(do_facet ost1 "$LCTL get_param -n debug_path") ||
		error "can't get OST debug path"
	stack_trap "do_facet ost1 \"$LCTL set_param debug_path=$path; \
		rm -f $dump.*\"" EXIT
	echo "Failing mds1 and ost1"
	shutdown_facet ost1
	shutdown_facet mds1
	change_active mds1
	change_active ost1

	mount_facet mds1 || error "Restart of mds1 failed"
	#define OBD_FAIL_MDS_DELAY_DELORPHAN	 0x16e
	do_facet mds1 "$LCTL set_param fail_loc=0x16e fail_val=45" ||
		error "can't set fail_loc"
	do_facet ost1 "$LCTL clear; rm -f $dump.*"
	# Keep the recreation messages until lost_object_recreated reads them.
	# A recovery longer than OBD_RECOVERY_TIME_SOFT dumps the log to $dump.
	do_facet ost1 "$LCTL set_param debug=ha debug_path=$dump" ||
		error "can't set OST debug mask"
	PTLDEBUG=ha mount_facet ost1 || error "Restart of ost1 failed"
	do_facet ost1 $LCTL set_param fail_loc=0
	wait_recovery_complete ost1 || error "OST recovery not done"
}

# ost_object_id <file>: print the sequence and the ID of the object of <file>
ost_object_id() {
	$LFS getstripe $1 | awk '$1 ~ /^[0-9]+$/ && $4 ~ /^0x/ { print $4, $2 }'
}

# lost_object_log <log>: save the OST debug log since the failover in <log>
lost_object_log() {
	do_facet ost1 "ls $TMP/$tfile.dump.* 2>/dev/null |
		xargs -rn1 $LCTL debug_file; $LCTL dk" > $1
}

# lost_object_recreated <file>...: check the OST recreated the objects of the
# files
lost_object_recreated() {
	local log=$TMP/$tfile.ost.log
	local file
	local oid
	local seq

	lost_object_log $log
	for file; do
		read seq oid < <(ost_object_id $file)
		[[ -n $oid ]] || error "no object for $file"
		grep -q "recreating objects [0-9]* to $oid of seq $seq" $log ||
			error "object $seq:$oid of $file was not recreated"
	done
	rm -f $log
	clients_up || error "clients_up failed"
}

test_12c() {
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile
	local pid

	lost_object_prepare $dir

	# the client holds the lock and the dirty pages, and sends no write
	# until the OST is back
	multiop_bg_pause $file Ow4096_yc || error "multiop failed"
	pid=$!
	stack_trap "kill -9 $pid 2>/dev/null || true"

	lost_object_failover

	kill -USR1 $pid
	wait $pid || error "fsync after failover failed"
	lost_object_recreated $file
	(( $(stat -c %s $file) == 4096 )) ||
		error "$file is $(stat -c %s $file) bytes, not 4096"
}
run_test 12c "write with cached lock to object lost in MDT and OST failover"

test_12d() {
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile

	lost_object_prepare $dir
	# create the object without any OST request
	$LFS setstripe -o 0 $file || error "can't create $file"

	lost_object_failover

	# OST_SYNC takes no lock, so nothing makes it wait for orphan cleanup
	$MULTIOP $file oO_RDWR:yc || error "fsync failed"
	lost_object_recreated $file
}
run_test 12d "fsync of object lost in MDT and OST failover"

test_12e() {
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile

	lost_object_prepare $dir
	# the write and fsync are lost, but the read lock stays cached
	$MULTIOP $file Ow4096yc || error "write $file failed"

	lost_object_failover

	dd if=$file of=/dev/null bs=4096 count=1 iflag=direct ||
		error "read failed"
	lost_object_recreated $file
}
run_test 12e "read with cached lock of object lost in MDT and OST failover"

test_12f() {
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile
	local pid

	lost_object_prepare $dir

	multiop_bg_pause $file Ow4096_T1024c || error "multiop failed"
	pid=$!
	stack_trap "kill -9 $pid 2>/dev/null || true"

	lost_object_failover

	kill -USR1 $pid
	wait $pid || error "truncate after failover failed"
	lost_object_recreated $file
	(( $(stat -c %s $file) == 1024 )) ||
		error "$file is $(stat -c %s $file) bytes, not 1024"
}
run_test 12f "truncate with cached lock of object lost in MDT and OST failover"

test_12g() {
	check_fallocate_or_skip ost1
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile
	local pid

	lost_object_prepare $dir

	multiop_bg_pause $file Ow4096_c || error "multiop failed"
	pid=$!
	stack_trap "kill -9 $pid 2>/dev/null || true"

	lost_object_failover

	fallocate -l 16384 $file || error "fallocate failed"
	kill -USR1 $pid
	wait $pid || error "close failed"
	lost_object_recreated $file
}
run_test 12g "fallocate with cached lock of object lost in MDT and OST failover"

# ost_object_field <file> <field>: print a field of the debugfs stat of the
# OST object of <file>, such as "User:" or "mtime:"
ost_object_field() {
	local file=$1
	local field=$2
	local path
	local oid
	local seq

	read seq oid < <(ost_object_id $file)
	path=/O/${seq#0x}/d$((oid % 32))/$(printf %x $oid)
	do_facet ost1 "sync; $DEBUGFS -c -R 'stat $path' $(ostdevname 1)" \
		2>/dev/null | awk -v f=$field '{ for (i = 1; i < NF; i++)
			if ($i == f) { print $(i + 1); exit } }'
}

test_12h() {
	[[ $(facet_fstype ost1) == ldiskfs ]] || skip "ldiskfs only"
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile
	local uid
	local i

	lost_object_prepare $dir
	$LFS setstripe -o 0 $file || error "can't create $file"

	lost_object_failover

	# the MDT sends the new owner to the OST object
	chown $RUNAS_ID:$RUNAS_GID $file || error "chown failed"
	for ((i = 0; i < 90; i++)); do
		uid=$(ost_object_field $file User:)
		[[ $uid == $RUNAS_ID ]] && break
		sleep 1
	done
	[[ $uid == $RUNAS_ID ]] || error "OST object of $file owned by '$uid'"
	lost_object_recreated $file
}
run_test 12h "chown of object lost in MDT and OST failover"

test_12i() {
	[[ $(facet_fstype ost1) == ldiskfs ]] || skip "ldiskfs only"
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile
	local mtime=1500000000
	local t
	local i

	lost_object_prepare $dir
	$LFS setstripe -o 0 $file || error "can't create $file"

	lost_object_failover

	# the client sends the new mtime to the OST object
	touch -m -d @$mtime $file || error "touch failed"
	for ((i = 0; i < 90; i++)); do
		t=$(ost_object_field $file mtime:)
		[[ -n $t ]] && (( ${t%%:*} == mtime )) && break
		sleep 1
	done
	[[ -n $t ]] && (( ${t%%:*} == mtime )) ||
		error "mtime of OST object is '$t'"
	lost_object_recreated $file
}
run_test 12i "setattr of object lost in MDT and OST failover"

test_12j() {
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile
	local start
	local size

	lost_object_prepare $dir
	$LFS setstripe -o 0 $file || error "can't create $file"
	cancel_lru_locks osc

	lost_object_failover

	# the glimpse must not wait for orphan cleanup
	start=$SECONDS
	size=$(stat -c %s $file) || error "stat failed"
	(( size == 0 )) || error "$file is $size bytes, not 0"
	(( SECONDS - start < 30 )) ||
		error "stat took $((SECONDS - start)) seconds"
	clients_up || error "clients_up failed"
}
run_test 12j "stat of object lost in MDT and OST failover"

test_12k() {
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile

	lost_object_prepare $dir
	$LFS setstripe -o 0 $file || error "can't create $file"
	cancel_lru_locks osc

	lost_object_failover

	# with no lock cached, OST_GETATTR takes a server-side lock
	$LFS data_version -r $file || error "data_version failed"
	lost_object_recreated $file
}
run_test 12k "data version of object lost in MDT and OST failover"

test_12l() {
	lost_object_check_env

	local dir=$DIR/$tdir
	local files=($dir/$tfile.fiemap $dir/$tfile.ladvise $dir/$tfile.seek)
	local file

	lost_object_prepare $dir
	# in order of object ID, so that each request recreates its own
	for file in ${files[@]}; do
		$MULTIOP $file Ow4096yc || error "write $file failed"
	done

	lost_object_failover

	filefrag -v ${files[0]} || error "fiemap failed"
	$LFS ladvise -a willread -s 0 -e 4096 ${files[1]} ||
		error "ladvise failed"
	lseek_test -d 0 ${files[2]} || error "lseek failed"
	lost_object_recreated ${files[@]}
}
run_test 12l "fiemap, ladvise and seek of object lost in MDT and OST failover"

test_12m() {
	lost_object_check_env

	local dir=$DIR/$tdir
	local file=$dir/$tfile
	local log=$TMP/$tfile.ost.log
	local oid
	local seq

	mount_client $MOUNT2 || error "can't mount $MOUNT2"
	stack_trap "umount_client $MOUNT2"
	lost_object_prepare $dir
	$LFS setstripe -o 0 $file || error "can't create $file"
	read seq oid < <(ost_object_id $file)

	lost_object_failover
	wait_recovery_complete mds1 || error "MDT recovery not done"

	# keep the data dirty in one client while another unlinks the file,
	# so that only the OST destroy can discard it; a truncate would
	# recreate the object
	dd if=/dev/zero of=$file bs=4096 count=1 conv=notrunc ||
		error "write failed"
	rm $DIR2/$tdir/$tfile || error "can't unlink $tfile"
	wait_delete_completed_mds || error "destroy not sent"
	sync
	cancel_lru_locks osc

	lost_object_log $log
	stack_trap "rm -f $log"
	! grep "recreating objects [0-9]* to $oid of seq $seq" $log ||
		error "write recreated object $seq:$oid of unlinked $file"
	clients_up || error "clients_up failed"
}
run_test 12m "destroy of object lost in MDT and OST failover discards data"

test_13() {
	(( $OST1_VERSION >= $(version_code 2.17.57) )) ||
		skip "need OST >= 2.17.57 for merged recovery statistics"

	$LFS setstripe -i 0 -c 1 $DIR/$tfile || error "setstripe failed"
	dd if=/dev/zero of=$DIR/$tfile count=1 bs=1M > /dev/null ||
		error "first write failed"
	replay_barrier ost1
	dd if=/dev/zero of=$DIR/$tfile count=1 bs=1M > /dev/null ||
		error "second write failed"
	fail ost1

	local ost=$(facet_svc ost1)
	local histfile=$TMP/$tfile-hist.out
	local topfile=$TMP/$tfile-top.out
	local delayfile=$TMP/$tfile-delay.out
	local nid

	if remote_ost; then
		nid=($($LCTL list_nids))
	else
		nid="0@lo"
	fi

	stack_trap "rm -f $histfile $topfile $delayfile"

	local hist="obdfilter.$ost.recovery_histogram"
	local top="obdfilter.$ost.recovery_top"
	local delay="obdfilter.$ost.exports.${nid//./\\.}.recovery_delay"

	do_facet ost1 "$LCTL get_param -n $hist" | tee $histfile
	do_facet ost1 "$LCTL get_param -n $top" | tee $topfile
	do_facet ost1 "$LCTL get_param -n $delay" | tee $delayfile

	local phase

	for phase in reconnect req_replay lock_replay; do
		grep -q "^${phase}_delay_seconds_samples:" $histfile ||
			error "$hist missing ${phase}_delay_seconds_samples"
		grep -q "^client_${phase}_top:" $topfile ||
			error "$top missing client_${phase}_top"
		grep -q "^${phase}_delay:" $delayfile ||
			error "$delay missing ${phase}_delay"
		! grep -q "^${phase}_delay:[[:space:]]*never" $delayfile ||
			error "$delay ${phase}_delay is 'never' after recovery"
	done

	[[ $(cat $topfile) =~ $nid ]] ||
		error "$top does not contain $nid"

	verify_yaml_available || skip_env "YAML verification not installed"
	verify_yaml < $histfile || error "$hist is not YAML"
	verify_yaml < $topfile || error "$top is not YAML"
	verify_yaml < $delayfile || error "$delay is not YAML"
}
run_test 13 "obdfilter recovery_histogram/top/delay after OST failover"

complete_test $SECONDS
check_and_cleanup_lustre
exit_status
