#!/bin/bash
#
# Tests run-valgrind-qtests.sh with a stand-in valgrind and stand-in test files: test-run-valgrind-qtests.sh
#
# The stand-in valgrind runs no program: it writes the synthetic reports that the "# scenario:" line of the test file
# names (for the test's own process and for a child process, each to its own file, as --log-file=<test>.vg.%p does) and
# exits as valgrind would. Checks that the runner:
# - passes a test whose reports are clean, also one whose child's report has only its header;
# - fails a test with a child report that has errors ("ERROR SUMMARY: 1"), that was ended by a signal ("Process
#   terminating"), that shows an internal valgrind failure ("the 'impossible' happened"), that has an error record but
#   no error summary, that is empty or that cannot be read (a dangling link; also a file without read permission,
#   unless run as root), and a test without any report, whether or not valgrind exits nonzero for the test's process;
# - fails a test for which valgrind exits nonzero (99 for an error, or the test's own failure);
# - prints the reports that fail, and not the clean ones;
# - selects the test files without "qlib/", without a "# valgrind: skip" line and not named *.aot.qtest, also when no
#   file has a skip line (as --list and for a run), and fails a run that selects no test file;
# - fails when its own runner fails: when xargs exits nonzero (a test's shell killed, which stops xargs before the
#   tests that it has not started), when xargs exits nonzero although every test has a result (a stand-in xargs that
#   exits with 125 after the real one), and when a test has no result although xargs exits with 0 (a stand-in xargs
#   that drops a result line), naming the tests without a result.
# Runs every check with each awk available (the default awk, mawk, gawk, nawk, original-awk, busybox awk), as
# REPORT_CHECK must work with each one that a CI image can have. Run it as root and as another user: root reads a
# report without read permission, so that case runs only for another user (it prints whether it runs). Takes about
# 2 s. Exits nonzero on the first failed check.
#
# Copyright 2026 Qore Technologies, s.r.o.

set -e

runner=$(cd "$(dirname "$0")" && pwd)/run-valgrind-qtests.sh
dir=$(mktemp -d)
trap 'chmod -R u+rwX "${dir}" 2> /dev/null; rm -rf "${dir}"' EXIT

# the awk of the checks running, for the messages
awk_name=

fail() {
    echo "test-run-valgrind-qtests.sh: FAILED (awk: ${awk_name}): $*" >&2
    if [ -f "${dir}/out.txt" ]; then
        sed 's/^/    | /' "${dir}/out.txt" >&2
    fi
    exit 1
}

# the stand-in valgrind
mkdir "${dir}/bin"
cat > "${dir}/bin/valgrind" <<'EOF'
#!/bin/sh
# writes the reports of the scenario of the test file (the last argument) and exits as valgrind would
log=
for arg in "$@"; do
    case "${arg}" in
        --log-file=*)
            log=${arg#--log-file=}
            ;;
    esac
    test_file=${arg}
done
prefix=${log%\%p}
scenario=$(sed -n 's/^# scenario: //p' "${test_file}")
main=$$
child=${main}0

# header PID COMMAND
header() {
    printf '==%s== Memcheck, a memory error detector\n' "$1"
    printf "==%s== Copyright (C) 2002-2024, and GNU GPL'd, by Julian Seward et al.\n" "$1"
    printf '==%s== Using Valgrind-3.26.0 and LibVEX; rerun with -h for copyright info\n' "$1"
    printf '==%s== Command: %s\n' "$1" "$2"
    printf '==%s== Parent PID: 1\n' "$1"
    printf '==%s== \n' "$1"
}

# summary PID ERRORS
summary() {
    printf '==%s== \n' "$1"
    printf '==%s== HEAP SUMMARY:\n' "$1"
    printf '==%s==     in use at exit: 0 bytes in 0 blocks\n' "$1"
    printf '==%s==   total heap usage: 10 allocs, 10 frees, 1,024 bytes allocated\n' "$1"
    printf '==%s== \n' "$1"
    printf '==%s== All heap blocks were freed -- no leaks are possible\n' "$1"
    printf '==%s== \n' "$1"
    printf '==%s== For lists of detected and suppressed errors, rerun with: -s\n' "$1"
    printf '==%s== ERROR SUMMARY: %s errors from %s contexts (suppressed: 0 from 0)\n' "$1" "$2" "$2"
}

# invalid_read PID
invalid_read() {
    printf '==%s== Invalid read of size 8\n' "$1"
    printf '==%s==    at 0x4001234: main (child.c:5)\n' "$1"
    printf '==%s==  Address 0x0 is not stack'"'"'d, malloc'"'"'d or (recently) free'"'"'d\n' "$1"
    printf '==%s== \n' "$1"
}

rc=0
# the report of the test's own process
case "${scenario}" in
    no-report|abort-runner)
        ;;
    vg-error)
        { header "${main}" "qore -b -p enable-debug ${test_file}"; invalid_read "${main}"; summary "${main}" 1; } \
            > "${prefix}${main}"
        rc=99
        ;;
    *)
        { header "${main}" "qore -b -p enable-debug ${test_file}"; summary "${main}" 0; } > "${prefix}${main}"
        ;;
esac
# the report of its child
case "${scenario}" in
    clean)
        { header "${child}" "child clean"; summary "${child}" 0; } > "${prefix}${child}"
        ;;
    child-header-only)
        header "${child}" "child exec'ing a skipped tool" > "${prefix}${child}"
        ;;
    child-errors)
        { header "${child}" "child errors"; invalid_read "${child}"; summary "${child}" 1; } > "${prefix}${child}"
        ;;
    child-terminating)
        {
            header "${child}" "child terminating"
            printf '==%s== Process terminating with default action of signal 11 (SIGSEGV)\n' "${child}"
            printf '==%s==    at 0x4001234: main (child.c:5)\n' "${child}"
            summary "${child}" 0
        } > "${prefix}${child}"
        ;;
    child-impossible)
        # with an error summary, so that only the "impossible" line can fail it
        {
            header "${child}" "child impossible"
            printf '\nvalgrind: m_mallocfree.c:303 (get_bszB_as_is): Assertion failed.\n'
            printf "valgrind: the 'impossible' happened:\n"
            printf '   Heap block lo/hi size mismatch\n'
            summary "${child}" 0
        } > "${prefix}${child}"
        ;;
    child-no-summary)
        { header "${child}" "child no summary"; invalid_read "${child}"; } > "${prefix}${child}"
        ;;
    child-empty)
        : > "${prefix}${child}"
        ;;
    child-dangling)
        ln -s "${prefix}none" "${prefix}${child}"
        ;;
    child-unreadable)
        { header "${child}" "child unreadable"; summary "${child}" 0; } > "${prefix}${child}"
        chmod 000 "${prefix}${child}"
        ;;
    test-failure)
        rc=1
        ;;
    abort-runner)
        # the runner's shell that started this test (env execs valgrind): xargs stops when it is killed by a signal
        kill -KILL "${PPID}"
        ;;
esac
exit ${rc}
EOF
chmod +x "${dir}/bin/valgrind"

# make_tree DIR SCENARIO...: a source tree with the runner and one test file a scenario, named after it; a scenario
# "skip", "qlib" or "aot" gives a file that the runner must not select
make_tree() {
    local tree=$1 scenario
    shift
    mkdir -p "${tree}/test/docker_test"
    cp "${runner}" "${tree}/test/docker_test/"
    for scenario in "$@"; do
        case "${scenario}" in
            skip)
                printf '# scenario: clean\n# valgrind: skip - no C++ code\n' > "${tree}/test/skip.qtest"
                ;;
            qlib)
                printf '# scenario: clean\n%%requires ../qlib/WSDL.qm\n' > "${tree}/test/qlib.qtest"
                ;;
            aot)
                printf '# scenario: clean\n' > "${tree}/test/clean.aot.qtest"
                ;;
            *)
                printf '#!/usr/bin/env qore\n# scenario: %s\n' "${scenario}" > "${tree}/test/${scenario}.qtest"
                ;;
        esac
    done
}

# run TREE ARGS...: runs the runner of the tree with the awk and the stand-in valgrind, and with the directories of
# extra_path first in the PATH, its output in out.txt; sets rc
extra_path=
run() {
    local tree=$1
    shift
    rc=0
    PATH="${extra_path}${awk_dir}:${dir}/bin:${PATH}" "${tree}/test/docker_test/run-valgrind-qtests.sh" "$@" \
        > "${dir}/out.txt" 2>&1 || rc=$?
}

# a stand-in xargs that runs the real one, drops the first result line and exits with 0: a test without a result that
# the exit status of xargs does not show
real_xargs=$(command -v xargs)
mkdir "${dir}/xargs-drop"
printf '#!/bin/sh\n"%s" "$@" | sed 1d\n' "${real_xargs}" > "${dir}/xargs-drop/xargs"
chmod +x "${dir}/xargs-drop/xargs"
# a stand-in xargs that runs the real one, keeping every result line, and exits with 125: the runner's failure that
# only the exit status of xargs shows
mkdir "${dir}/xargs-fail"
printf '#!/bin/sh\n"%s" "$@"\nexit 125\n' "${real_xargs}" > "${dir}/xargs-fail/xargs"
chmod +x "${dir}/xargs-fail/xargs"

# expect_line LINE: fails unless the output has the line
expect_line() {
    if ! grep -q -x -F -e "$1" "${dir}/out.txt"; then
        fail "no line \"$1\""
    fi
}

# expect_count N ERE: fails unless the output has N lines matching the extended regular expression
expect_count() {
    local n
    n=$(grep -c -E -e "$2" "${dir}/out.txt" || true)
    if [ "${n}" != "$1" ]; then
        fail "${n} lines match \"$2\", not $1"
    fi
}

passing="clean child-header-only"
failing="child-errors child-terminating child-impossible child-no-summary child-empty child-dangling no-report vg-error"
failing="${failing} test-failure"
if [ "$(id -u)" != 0 ]; then
    # root reads a file without read permission
    failing="${failing} child-unreadable"
    echo "test-run-valgrind-qtests.sh: uid $(id -u): the report without read permission is checked"
else
    echo "test-run-valgrind-qtests.sh: uid 0: the report without read permission is not checked (root reads it)"
fi

# the awks to check, each by a wrapper "awk" in a directory of its own, which runs the program by its absolute path (as
# the wrapper itself is "awk" first in the PATH); an awk that is a link to one already listed is skipped (the default
# awk is a link to one of the others, or to busybox)
awks=
awk_dirs=
# add_awk NAME PROGRAM: adds the program if it exists and runs awk code
add_awk() {
    local name=$1 path real cmd
    path=$(command -v "$2" 2> /dev/null) || return 0
    real=$(readlink -f "${path}")
    case " ${awks} " in
        *" ${real} "*)
            return 0
            ;;
    esac
    cmd=${real}
    if [ "${real##*/}" = busybox ]; then
        cmd="${real} awk"
    fi
    if ! ${cmd} 'BEGIN { exit 0 }' 2> /dev/null; then
        return 0
    fi
    awks="${awks} ${real}"
    mkdir -p "${dir}/awk-${name}"
    printf '#!/bin/sh\nexec %s "$@"\n' "${cmd}" > "${dir}/awk-${name}/awk"
    chmod +x "${dir}/awk-${name}/awk"
    awk_dirs="${awk_dirs} ${name}"
}
add_awk awk awk
add_awk mawk mawk
add_awk gawk gawk
add_awk nawk nawk
add_awk original-awk original-awk
add_awk busybox busybox

for awk_name in ${awk_dirs}; do
    awk_dir="${dir}/awk-${awk_name}"
    tree="${dir}/${awk_name}"

    # the report checks and the results, with parallel tests and a RUNNER prefix
    # shellcheck disable=SC2086
    make_tree "${tree}/reports" ${passing} ${failing} skip qlib aot
    run "${tree}/reports" 3 env
    if [ "${rc}" != 1 ]; then
        fail "the runner exited with ${rc}, not 1"
    fi
    for scenario in ${passing}; do
        expect_line "PASS test/${scenario}.qtest"
    done
    for scenario in ${failing}; do
        expect_line "FAIL test/${scenario}.qtest"
        expect_line "    test/${scenario}.qtest"
    done
    expect_count "$(echo ${passing} ${failing} | wc -w)" '^(PASS|FAIL) '
    expect_count 0 '(skip|qlib|aot)\.qtest'
    expect_count 0 'WITHOUT A RESULT|xargs exited'
    # the reports that fail are printed, the clean ones are not: the report of the test's own process of vg-error and
    # those of the children with a header and an error
    expect_count 1 '^==[0-9]+== Command: qore '
    expect_count 1 '^==[0-9]+== Command: child errors$'
    expect_count 1 '^==[0-9]+== Command: child terminating$'
    expect_count 1 '^==[0-9]+== Command: child impossible$'
    expect_count 1 '^==[0-9]+== Command: child no summary$'
    expect_count 0 '^==[0-9]+== Command: child (clean|exec)'
    expect_count 1 '^---- valgrind report child-empty\.qtest\.vg\.[0-9]+$'
    expect_count 1 '^---- the valgrind reports cannot be read \(or there are none\): .*child-dangling\.qtest\.vg\.'
    expect_count 1 '^---- the valgrind reports cannot be read \(or there are none\): .*no-report\.qtest\.vg\.\*'

    # the selection: --list and a passing run, also when no file has a skip line
    make_tree "${tree}/list" clean child-header-only skip qlib aot
    run "${tree}/list" --list
    if [ "${rc}" != 0 ] || [ "$(cat "${dir}/out.txt")" != "test/child-header-only.qtest
test/clean.qtest" ]; then
        fail "--list exited with ${rc} or listed other files"
    fi
    make_tree "${tree}/noskip" clean child-header-only
    run "${tree}/noskip" --list
    if [ "${rc}" != 0 ] || [ "$(cat "${dir}/out.txt")" != "test/child-header-only.qtest
test/clean.qtest" ]; then
        fail "--list without a skip line exited with ${rc} or listed other files"
    fi
    run "${tree}/noskip" 2
    if [ "${rc}" != 0 ]; then
        fail "the run without a skip line exited with ${rc}, not 0"
    fi
    expect_line "PASS test/clean.qtest"
    expect_line "PASS test/child-header-only.qtest"
    expect_count 2 '^(PASS|FAIL) '

    # no test file selected
    make_tree "${tree}/none" skip qlib aot
    run "${tree}/none" --list
    if [ "${rc}" != 0 ] || [ -s "${dir}/out.txt" ]; then
        fail "--list with no test file selected exited with ${rc} or listed files"
    fi
    run "${tree}/none" 2
    if [ "${rc}" != 1 ]; then
        fail "the run with no test file selected exited with ${rc}, not 1"
    fi
    expect_line "run-valgrind-qtests.sh: no test file is selected"

    # the runner's own failure: the shell of the first test (in sorted order) is killed, and xargs (one test at a
    # time) starts no other
    make_tree "${tree}/killed" abort-runner clean child-header-only
    run "${tree}/killed" 1
    if [ "${rc}" != 1 ]; then
        fail "the run whose shell was killed exited with ${rc}, not 1"
    fi
    expect_count 0 '^(PASS|FAIL) '
    expect_line "the valgrind test runner failed: xargs exited with 125"
    expect_line "VALGRIND TEST FILES WITHOUT A RESULT:"
    expect_line "    test/abort-runner.qtest"
    expect_line "    test/clean.qtest"
    expect_line "    test/child-header-only.qtest"

    # xargs exits nonzero although every test has a result
    make_tree "${tree}/xargs-failed" clean child-header-only
    extra_path="${dir}/xargs-fail:"
    run "${tree}/xargs-failed" 2
    extra_path=
    if [ "${rc}" != 1 ]; then
        fail "the run whose xargs exited with 125 exited with ${rc}, not 1"
    fi
    expect_line "PASS test/clean.qtest"
    expect_line "PASS test/child-header-only.qtest"
    expect_line "the valgrind test runner failed: xargs exited with 125"
    expect_count 0 'WITHOUT A RESULT'

    # a test without a result although xargs exits with 0: the stand-in xargs drops the result of the first test (in
    # sorted order, one test at a time)
    make_tree "${tree}/dropped" clean child-header-only
    extra_path="${dir}/xargs-drop:"
    run "${tree}/dropped" 1
    extra_path=
    if [ "${rc}" != 1 ]; then
        fail "the run with a dropped result exited with ${rc}, not 1"
    fi
    expect_line "PASS test/clean.qtest"
    expect_count 1 '^(PASS|FAIL) '
    expect_count 0 'xargs exited'
    expect_line "VALGRIND TEST FILES WITHOUT A RESULT:"
    expect_line "    test/child-header-only.qtest"
    expect_count 0 '^    test/clean\.qtest$'

    awk_cmd=$(sed -n 's/^exec \(.*\) "\$@"$/\1/p' "${awk_dir}/awk")
    echo "test-run-valgrind-qtests.sh: awk ${awk_name} (${awk_cmd}): all checks passed"
done
