#!/bin/bash
#
# Runs the native module's Qore tests under valgrind: run-valgrind-qtests.sh JOBS [RUNNER...]
# Prints the selected test files, one per line: run-valgrind-qtests.sh --list
#
# The selected tests are the test files without a "qlib/" reference: they exercise the C++ module and its bundled
# libxml2. The WSDL/SOAP tests, which load the in-repo modules by path (%requires ../qlib/WSDL.qm) and mostly exercise
# their Qore code, are left out, as valgrind is about 50 times slower than a normal run. Tests that load in-repo
# modules by name are selected: they find them through the module path, which the CI job sets to the checkout's qlib
# first (QORE_MODULE_DIR) and most tests prepend themselves (%prepend-module-path "${SCRIPT_DIR}/../qlib", without
# "qlib/"). Seven of them load in-repo modules (WSDL, WebDavHandler, SaxDataProvider, XmlRpcClientIo), among them
# xml.qtest, the main test of the native API; they are kept under valgrind, and the path rules of
# .gitlab/ci/module-xml.yml cover those modules (test-change-rules.py checks it). Every test must report no valgrind error
# and no definitely or indirectly lost memory. QORE_PCRE2_NO_JIT=1 makes PCRE2 use its interpreter: its JIT
# matcher reads past a subject's length in SIMD blocks, which valgrind reports as an uninitialised read. JOBS tests
# run in parallel; RUNNER, if given, prefixes each command (for example "gosu qore:qore"). Exits nonzero if any test
# fails or reports a valgrind error, if no test file is selected, or if a selected test has no result (the runner
# itself failed: for example a test's shell was killed, which stops xargs before the remaining tests).
#
# valgrind follows the processes that the tests start (--trace-children=yes), with the same options: the shell of
# backquote() and system(), and the child qore processes and AOT executables that it starts (the qcc-compiled fixture
# of test/xml-short-string.qtest, the child qore with a decimal comma of test/xml-numeric-locale.qtest). Each process
# writes its valgrind report to a file of its own (--log-file=<test>.vg.<pid>), not to its stderr, which a test may
# redirect, parse or discard. A test fails if valgrind exits nonzero for its own process (a test failure, or 99 for a
# valgrind error; a definitely or indirectly lost block counts as an error) or if the report of any of its processes
# has errors, was ended by a signal or shows an internal valgrind failure, if a report has no error summary but more
# than its header (an error record of a process that ended before its summary, for example one killed), if a report
# cannot be read or is empty (a process that ended before valgrind wrote its header), or if the test has no report at
# all: a child fails its test whether or not the test checks the child's exit status. A report that has only its
# header passes: that of a subshell that execs a skipped tool. The reports that fail are printed with the failures,
# the reports of the clean processes (the shells, for example) are not. A process that execs another traced program
# keeps its process ID, and the new program's valgrind truncates the report file: errors that the process had before
# the exec are lost (dash runs the last command of "sh -c" this way; dash itself has none). "%n" in the file name does
# not help, as it counts the files of one valgrind run, which starts again with the new program (checked with
# valgrind 3.26.0).
#
# What the reports cannot show: a child killed with SIGKILL before valgrind wrote an error leaves a report with only
# its header, which passes (valgrind cannot record the kill; only the test's check of the child's exit status sees
# it). The reports are checked when the test's own process has ended: a background child that outlives it is checked
# while it still runs (a report with only its header passes, one with an error record but no summary yet fails); no
# selected test leaves such a child. Two processes of one test with the same process ID (the ID reused after the first
# one ended) write the same report file, and the second truncates the first one's report; pid_max makes that
# practically impossible within one test.
#
# Valgrind does not trace the external tools in SKIP_CHILDREN (matched against the path of the executable; a "*" also
# matches "/"), and so none of the processes that they start either: the compilers (qcc, an LLVM compiler, would take
# minutes under valgrind; the C compiler of the shim of test/xml-numeric-locale.qtest, also the one that $CC names),
# localedef, litmus and ln (the ln of Ubuntu, a program of the Rust coreutils, loses memory of its own, which is not an
# error of the module). A shell cannot be skipped, as the commands that it starts would not be traced either; dash
# under valgrind reports no error and loses no memory.
#
# A test that exercises no C++ code can leave the selection with a line "# valgrind: skip - <why>" in its file (for
# example one that loads every in-repo module in child qore processes: test/RestrictedProgramLoad.qtest).
# test-change-rules.py checks the paths of the selected tests only. The AOT runner (run-aot-qtests.sh) runs only
# tests with a "qlib/" reference, which such a test does not have.
#
# test-run-valgrind-qtests.sh tests this script with a stand-in valgrind and synthetic reports.
#
# Copyright 2026 Qore Technologies, s.r.o.

set -e

src_dir=$(cd "$(dirname "$0")/../.." && pwd)
cd "${src_dir}"

# succeeds if the file has a line matching the extended regular expression, fails if not, and ends the script if the
# file cannot be read (grep's exit status 2)
has_line() {
    local rc=0
    grep -q -E -e "$1" -- "$2" || rc=$?
    if [ ${rc} -gt 1 ]; then
        echo "run-valgrind-qtests.sh: cannot read $2" >&2
        exit 2
    fi
    return ${rc}
}

# the selected test files, one per line (see above)
tests=
for test in test/*.qtest; do
    if [ ! -e "${test}" ]; then
        continue
    fi
    case "${test}" in
        *.aot.qtest)
            continue
            ;;
    esac
    if has_line 'qlib/' "${test}" || has_line '^# valgrind: skip( |$)' "${test}"; then
        continue
    fi
    tests="${tests}${tests:+
}${test}"
done
if [ "$1" = "--list" ]; then
    if [ -n "${tests}" ]; then
        echo "${tests}"
    fi
    exit 0
fi
if [ -z "${tests}" ]; then
    echo "run-valgrind-qtests.sh: no test file is selected" >&2
    exit 1
fi

jobs=$1
shift
log_dir=$(mktemp -d)
trap 'rm -rf "${log_dir}"' EXIT
# the valgrind reports are written by the processes of the tests, which RUNNER can run as another user
vg_dir=$("$@" mktemp -d)
trap 'rm -rf "${log_dir}" "${vg_dir}"' EXIT

echo "valgrind: $(echo ${tests} | wc -w) native test files, ${jobs} in parallel"

export QORE_PCRE2_NO_JIT=1
export LOG_DIR="${log_dir}"
export VG_DIR="${vg_dir}"
export RUNNER="$*"
# the external tools that the selected tests start, which valgrind does not trace (see above); "gcc-*", "*-gcc" and
# "*-gcc-*" are the versioned and target-prefixed names (gcc-14, x86_64-linux-gnu-gcc-14), which no traced program
# has
SKIP_CHILDREN='*/qcc,*/cc,*/c++,*/gcc,*/g++,*/gcc-*,*-gcc,*-gcc-*,*/clang,*/clang++,*/clang-*,*/ccache'
SKIP_CHILDREN="${SKIP_CHILDREN},*/localedef,*/litmus,*/ln"
# the compiler that CC names: the base name of its first word ("ccache gcc" names ccache), unless it has a comma, which
# would split the list
cc_name=${CC%%[[:space:]]*}
cc_name=${cc_name##*/}
if [ -n "${cc_name}" ] && [ "${cc_name#*,}" = "${cc_name}" ]; then
    SKIP_CHILDREN="${SKIP_CHILDREN},*/${cc_name}"
fi
export SKIP_CHILDREN
# prints the names of the valgrind reports given that fail (see above), also those without a line (empty, or a
# directory, which gawk skips); exits nonzero if a report cannot be read, also if a glob matched no file and so gave
# its own text
export REPORT_CHECK='
    FNR == 1 { file = FILENAME; files[file] = 1 }
    /^==[0-9]+== ERROR SUMMARY: / { summary[file] = 1 }
    /^==[0-9]+== (ERROR SUMMARY: [1-9]|Process terminating)/ || /the .impossible. happened/ { failed[file] = 1 }
    # anything but the header lines and empty lines; a line without the "==PID== " prefix is body too, as valgrind
    # writes its own fatal failures without it (the "impossible happened" message, its host stack trace), and no
    # header line lacks it: valgrind escapes the arguments of "Command:" (a newline in an argument is written as "_")
    !/^==[0-9]+== (Memcheck, a memory error detector|Copyright \(C\) |Using Valgrind-|Command: |Parent PID: |$)/ {
        body[file] = 1
    }
    END {
        for (file in files) {
            if (failed[file] || (body[file] && !summary[file])) {
                print file
            }
        }
        for (i = 1; i < ARGC; i++) {
            if (!(ARGV[i] in files)) {
                print ARGV[i]
            }
        }
    }'
# prints "PASS test" or "FAIL test": FAIL if valgrind exits nonzero for the test's own process (a valgrind error or a
# test failure), or if a report of the test fails or cannot be read, or the test has none (see above)
echo "${tests}" | xargs -P "${jobs}" -I{} sh -c '
    name=$(basename {})
    if ${RUNNER} env -u DEBUGINFOD_URLS valgrind --error-exitcode=99 --leak-check=full \
            --trace-children=yes --trace-children-skip="${SKIP_CHILDREN}" --log-file="${VG_DIR}/${name}.vg.%p" \
            --errors-for-leak-kinds=definite,indirect --show-leak-kinds=definite,indirect \
            qore -b -p enable-debug {} > "${LOG_DIR}/${name}.log" 2>&1 \
        && bad=$(awk "${REPORT_CHECK}" "${VG_DIR}/${name}".vg.* 2>&1) && [ -z "${bad}" ]; then
        echo "PASS {}"
    else
        echo "FAIL {}"
    fi' | sort > "${log_dir}/results.txt"
# nonzero only if the runner itself failed, as the shell of each test exits with 0: 123 if one exited with 1-125, 124
# if one exited with 255, 125 if one was killed by a signal; the last two stop xargs, and the tests that it had not
# started yet have no result
xargs_rc=${PIPESTATUS[1]}

cat "${log_dir}/results.txt"
FAILED=$(grep '^FAIL ' "${log_dir}/results.txt" | cut -d' ' -f2)
# the selected tests without a result
MISSING=
while IFS= read -r test; do
    if ! grep -q -x -F -e "PASS ${test}" -e "FAIL ${test}" "${log_dir}/results.txt"; then
        MISSING="${MISSING} ${test}"
    fi
done <<< "${tests}"
if [ -n "${FAILED}" ]; then
    for test in ${FAILED}; do
        name=$(basename ${test})
        echo "==== ${test}"
        # the test's own failures
        grep -E 'FAILURE|Exception|Ran ' "${log_dir}/${name}.log" | head -100 || true
        # the valgrind reports that fail, of the test's process and of its children (a test whose own process fails is
        # not checked further, so they are checked here again); a long report also with its end, the leak and error
        # summaries
        if ! bad=$(awk "${REPORT_CHECK}" "${vg_dir}/${name}".vg.* 2>&1); then
            echo "---- the valgrind reports cannot be read (or there are none): ${bad}"
        else
            # one report name a line, as is (the log directory can have a space in its path); an empty output gives one
            # empty line, which is skipped
            printf '%s\n' "${bad}" | while IFS= read -r report; do
                if [ -z "${report}" ]; then
                    continue
                fi
                echo "---- valgrind report ${report##*/}"
                head -200 "${report}"
                if [ "$(wc -l < "${report}")" -gt 200 ]; then
                    echo "---- ..."
                    tail -n 15 "${report}"
                fi
            done
        fi
        # the end of the test's output, for the failures that the lines above do not show (an unhandled exception, a
        # module that cannot be loaded, the expected and actual values of an assertion)
        echo "---- the last 60 lines of the output of ${test}"
        tail -n 60 "${log_dir}/${name}.log"
    done
    echo "FAILED VALGRIND TEST FILES:"
    for test in ${FAILED}; do
        echo "    ${test}"
    done
fi
if [ "${xargs_rc}" -ne 0 ]; then
    echo "the valgrind test runner failed: xargs exited with ${xargs_rc}"
fi
if [ -n "${MISSING}" ]; then
    echo "VALGRIND TEST FILES WITHOUT A RESULT:"
    for test in ${MISSING}; do
        echo "    ${test}"
    done
fi
if [ -n "${FAILED}" ] || [ -n "${MISSING}" ] || [ "${xargs_rc}" -ne 0 ]; then
    exit 1
fi
