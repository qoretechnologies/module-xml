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
# of test/xml-short-string.qtest, the child qore with a decimal comma of test/xml-numeric-locale.qtest). Each process
# writes its valgrind report to a file of its own (--log-file=<test>.vg.<pid>), not to its stderr, which a test may
# redirect, parse or discard. A test fails if valgrind exits nonzero for its own process (a test failure, or 99 for a
# valgrind error; a definitely or indirectly lost block counts as an error) or if the report of any of its processes
# has errors, was ended by a signal or shows an internal valgrind failure: a child fails its test whether or not the
# test checks the child's exit status. The reports with errors are printed with the failures, the reports of the
# clean processes (the shells, for example) are not. A process that execs another traced program keeps its process
# ID, and the new program's valgrind truncates the report file: errors that the process had before the exec are lost
# (dash runs the last command of "sh -c" this way; dash itself has none).
#
# Valgrind does not trace the external tools in SKIP_CHILDREN (matched against the path of the executable; a "*" also
# matches "/"), and so none of the processes that they start either: the compilers (qcc, an LLVM compiler, would take
# minutes under valgrind; the C compiler of the shim of test/xml-numeric-locale.qtest, also the one that $CC names),
# localedef and litmus. A shell cannot be skipped, as the commands that it starts would not be traced either; dash
# under valgrind reports no error and loses no memory.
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
SKIP_CHILDREN="${SKIP_CHILDREN},*/localedef,*/litmus"
if [ -n "${CC}" ]; then
    SKIP_CHILDREN="${SKIP_CHILDREN},*/${CC##*/}"
fi
export SKIP_CHILDREN
# prints "PASS test" or "FAIL test": FAIL if valgrind exits nonzero for the test's own process (a valgrind error or a
# test failure), or if the report of any process of the test has errors, a fatal signal or an internal failure
echo "${tests}" | xargs -P "${jobs}" -I{} sh -c '
    name=$(basename {})
    if ${RUNNER} env -u DEBUGINFOD_URLS valgrind --error-exitcode=99 --leak-check=full \
            --trace-children=yes --trace-children-skip="${SKIP_CHILDREN}" --log-file="${VG_DIR}/${name}.vg.%p" \
            --errors-for-leak-kinds=definite,indirect --show-leak-kinds=definite,indirect \
            qore -b -p enable-debug {} > "${LOG_DIR}/${name}.log" 2>&1 \
        && ! grep -l -E "^==[0-9]+== (ERROR SUMMARY: [1-9]|Process terminating)|the .impossible. happened" \
            "${VG_DIR}/${name}".vg.* > /dev/null; then
        echo "PASS {}"
    else
        echo "FAIL {}"
    fi' | sort > "${log_dir}/results.txt"

cat "${log_dir}/results.txt"
FAILED=$(grep '^FAIL ' "${log_dir}/results.txt" | cut -d' ' -f2)
if [ -n "${FAILED}" ]; then
    for test in ${FAILED}; do
        name=$(basename ${test})
        echo "==== ${test}"
        # the test's own failures
        grep -E 'FAILURE|Exception|Ran ' "${log_dir}/${name}.log" | head -100 || true
        # the valgrind reports with errors, of the test's process and of its children (the test's own process fails
        # it before the reports are checked, so they are checked here again)
        grep -l -E "^==[0-9]+== (ERROR SUMMARY: [1-9]|Process terminating)|the .impossible. happened" \
                "${vg_dir}/${name}".vg.* 2>/dev/null | while read -r report; do
            echo "---- valgrind report ${report##*/}"
            head -200 "${report}"
        done
        # the end of the test's output, for the failures that the lines above do not show (an unhandled exception, a
        # module that cannot be loaded, the expected and actual values of an assertion)
        echo "---- the last 60 lines of the output of ${test}"
        tail -n 60 "${log_dir}/${name}.log"
    done
    echo "FAILED VALGRIND TEST FILES:"
    for test in ${FAILED}; do
        echo "    ${test}"
    done
    exit 1
fi
