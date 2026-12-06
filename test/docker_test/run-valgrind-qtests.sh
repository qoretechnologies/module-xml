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
# fails or reports a valgrind error.
#
# valgrind follows the processes that the tests start (--trace-children=yes), with the same options: the shell of
# backquote() and system(), and the child qore processes and AOT executables that it starts (the qcc-compiled fixture
# of test/xml-short-string.qtest, the child qore with a decimal comma of test/xml-numeric-locale.qtest). A child's
# valgrind error or definitely or indirectly lost memory makes it exit with 99, which fails the test that checks its
# exit status; its report goes to the child's stderr, which the test shows with the failure. Valgrind does not trace
# the external tools in SKIP_CHILDREN (matched against the path of the executable, so "*/" matches any directory) nor
# anything that they start: the compilers (qcc, an LLVM compiler, would take minutes under valgrind, and the cc and
# ld that it starts are not Qore code), localedef and litmus. A shell cannot be skipped, as the commands that it
# starts would not be traced either; dash under valgrind reports no error and loses no memory.
#
# A test that exercises no C++ code can leave the selection with a line "# valgrind: skip - <why>" in its file (for
# example one that loads every in-repo module in child qore processes: test/RestrictedProgramLoad.qtest).
# test-change-rules.py checks the paths of the selected tests only. The AOT runner (run-aot-qtests.sh) runs only
# tests with a "qlib/" reference, which such a test does not have.
#
# Copyright 2026 Qore Technologies, s.r.o.

set -e

src_dir=$(cd "$(dirname "$0")/../.." && pwd)
cd "${src_dir}"

tests=$(grep -L 'qlib/' test/*.qtest | grep -v '\.aot\.qtest$' | xargs grep -L -E '^# valgrind: skip( |$)')
if [ "$1" = "--list" ]; then
    echo "${tests}"
    exit 0
fi

jobs=$1
shift
log_dir=$(mktemp -d)
trap 'rm -rf "${log_dir}"' EXIT

echo "valgrind: $(echo ${tests} | wc -w) native test files, ${jobs} in parallel"

export QORE_PCRE2_NO_JIT=1
export LOG_DIR="${log_dir}"
export RUNNER="$*"
# the external tools that the selected tests start, which valgrind does not trace (see above)
export SKIP_CHILDREN='*/qcc,*/cc,*/gcc,*/clang,*/ld,*/localedef,*/litmus'
# prints "PASS test" or "FAIL test"; a nonzero valgrind exit is an error report or a test failure
echo "${tests}" | xargs -P "${jobs}" -I{} sh -c '
    log="${LOG_DIR}/$(basename {}).log"
    if ${RUNNER} env -u DEBUGINFOD_URLS valgrind --error-exitcode=99 --leak-check=full \
            --trace-children=yes --trace-children-skip="${SKIP_CHILDREN}" \
            --errors-for-leak-kinds=definite,indirect --show-leak-kinds=definite,indirect \
            qore -b -p enable-debug {} > "${log}" 2>&1; then
        echo "PASS {}"
    else
        echo "FAIL {}"
    fi' | sort > "${log_dir}/results.txt"

cat "${log_dir}/results.txt"
FAILED=$(grep '^FAIL ' "${log_dir}/results.txt" | cut -d' ' -f2)
if [ -n "${FAILED}" ]; then
    for test in ${FAILED}; do
        echo "==== ${test}"
        # the test's own failures, and the valgrind reports of the processes that report an error (a leak counts) or
        # that a signal ended:
        # the report of a child is in the test's output only where the test shows the child's output, usually in the
        # message of a failed assertion, whose lines QUnit indents, so the "==PID== " marks are matched anywhere in
        # a line; the reports of the processes without an error (the shells, for example) are left out
        log="${log_dir}/$(basename ${test}).log"
        awk 'NR == FNR {
                if (match($0, /==[0-9]+== (ERROR SUMMARY: [1-9]|Process terminating)/)) {
                    summary = substr($0, RSTART)
                    match(summary, /==[0-9]+==/)
                    bad[substr(summary, 1, RLENGTH)] = 1
                }
                next
            }
            /FAILURE|Exception|Ran / { print; next }
            match($0, /==[0-9]+==/) && (substr($0, RSTART, RLENGTH) in bad) { print }' "${log}" "${log}" | head -400
    done
    echo "FAILED VALGRIND TEST FILES:"
    for test in ${FAILED}; do
        echo "    ${test}"
    done
    exit 1
fi
