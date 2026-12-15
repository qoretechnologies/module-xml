#!/bin/bash
#
# Runs the Qore tests against the AOT-compiled modules of this build: run-aot-qtests.sh BUILD_DIR JOBS [RUNNER...]
#
# The tests load the in-repo modules from their sources (%requires ../qlib/<Module>.qm, %prepend-module-path
# "${SCRIPT_DIR}/../qlib", or by module name), which never exercises the native modules that the build compiles
# (QORE_BUILD_AOT_MODULES) and installs. For each test that loads one, this writes a copy beside the original (so
# relative fixture paths still resolve) that loads the modules by name instead, including in the sub-programs that
# tests parse, and runs it with BUILD_DIR/qlib-qmod first in the module path and without the source directory. A
# preflight check requires every module to resolve to its compiled .qmod. The copies run JOBS at a time
# (run-qtests.sh). RUNNER, if given, prefixes each test command (for example "gosu qore:qore").
# Note: test/RestrictedProgramLoad.qtest is excluded on purpose — it sets its own module path to the source qlib.
# Exits nonzero if any test fails.
#
# Copyright 2026 Qore Technologies, s.r.o.

set -e

build_dir=$(cd "$1" && pwd)
jobs=$2
shift 2
src_dir=$(cd "$(dirname "$0")/../.." && pwd)
qmod_dir="${build_dir}/qlib-qmod"
cd "${src_dir}"

# the compiled modules and, without the source directory, the rest of the module path
export QORE_MODULE_DIR="${qmod_dir}${QORE_MODULE_DIR:+:${QORE_MODULE_DIR}}"
export QORE_MODULE_DIR=$(echo "${QORE_MODULE_DIR}" | tr ':' '\n' | grep -v -x -F "${src_dir}/qlib" | paste -s -d ':')

# every module in qlib must have been compiled, and must load from the build: a missing .qmod would otherwise be
# replaced silently by the module's source or an installed copy
modules=$( (cd qlib && ls *.qm | sed 's/\.qm$//'; for d in */; do [ -f "${d}${d%/}.qm" ] && echo "${d%/}"; done) | sort)
for module in ${modules}; do
    if [ ! -f "${qmod_dir}/${module}.qmod" ] && [ ! -f "${qmod_dir}/${module}/${module}.qmod" ]; then
        echo "${module} has no AOT-compiled module in ${qmod_dir}; configure with QORE_BUILD_AOT_MODULES=ON" >&2
        exit 1
    fi
done
for module in ${modules}; do
    "$@" qore -e "%requires ${module}
string file = get_module_hash().\"${module}\".filename;
if (!file.equalPartial(\"${qmod_dir}/\")) {
    stderr.printf(\"%s loads from %s, not from ${qmod_dir}\\n\", \"${module}\", file);
    exit(1);
}"
done
echo "AOT modules: $(echo ${modules} | wc -w) load from ${qmod_dir}"

copies=()
list=$(mktemp)
cleanup() {
    rm -f "${copies[@]}" "${list}"
}
trap cleanup EXIT

module_re=$(printf '%s\n' ${modules} | paste -s -d '|')

FAILED=
for test in test/*.qtest; do
    case "${test}" in
        *.aot.qtest) continue ;;
    esac
    if ! grep -qE '(qlib/|%(prepend|append)-module-path[[:space:]].*\.\./qlib)' "${test}" \
            && ! grep -qEw "${module_re}" "${test}"; then
        continue
    fi
    copy="${test%.qtest}.aot.qtest"
    copies+=("${copy}")
    # load the in-repo modules by name, and drop the source directory from the module path
    sed -E -e '/^[[:space:]]*%prepend-module-path[[:space:]]+"\$\{SCRIPT_DIR\}\/\.\.\/qlib"[[:space:]]*$/d' \
        -e 's#%requires \.\./qlib/([A-Za-z0-9_]+/)?([A-Za-z0-9_]+)(\.qm)?#%requires \2#g' "${test}" > "${copy}"
    if grep -qE '(\.\./qlib/|%(prepend|append)-module-path[[:space:]].*\.\./qlib)' "${copy}"; then
        echo "${test}: unrewritten reference to ../qlib" >&2
        grep -nE '(\.\./qlib/|%(prepend|append)-module-path[[:space:]].*\.\./qlib)' "${copy}" >&2
        FAILED="${FAILED} ${test}"
        continue
    fi
    chmod +x "${copy}"
    echo "${copy}" >> "${list}"
done

echo "AOT test files to run: $(grep -c . "${list}" || true)"
rc=0
"${src_dir}/test/docker_test/run-qtests.sh" "${jobs}" "${list}" "$@" || rc=1
if [ -n "${FAILED}" ]; then
    echo "FAILED AOT TEST FILES (unrewritten reference to ../qlib):"
    for test in ${FAILED}; do
        echo "    ${test}"
    done
    rc=1
fi
exit ${rc}
