#!/bin/bash
#
# Tests run-aot-qtests.sh selection and rewriting on a stand-in tree: test-run-aot-qtests.sh
#
# Checks that run-aot-qtests.sh:
# - selects tests that load in-repo modules via %requires ../qlib/..., %prepend-module-path "${SCRIPT_DIR}/../qlib"
#   (without a literal "qlib/"), or by in-repo module name;
# - strips %prepend-module-path "${SCRIPT_DIR}/../qlib" and rewrites %requires ../qlib/... to %requires <Name>;
# - skips pure-C++ tests that reference no in-repo module and ignores existing *.aot.qtest copies;
# - fails loudly on unrewritten ../qlib/ or %prepend-module-path ... ../qlib references.
# Takes about 1 s. Exits nonzero on the first failed check.
#
# Copyright 2026 Qore Technologies, s.r.o.

set -e

src_script=$(cd "$(dirname "$0")" && pwd)/run-aot-qtests.sh
dir=$(mktemp -d)
trap 'rm -rf "${dir}"' EXIT

fail() {
    echo "test-run-aot-qtests.sh: FAILED: $*" >&2
    if [ -f "${dir}/out.txt" ]; then
        sed 's/^/    | /' "${dir}/out.txt" >&2
    fi
    exit 1
}

# Build a minimal stand-in source and build tree with a fake qore and run-qtests.sh
setup_tree() {
    local root="$1"
    rm -rf "${root}"
    mkdir -p "${root}/src/qlib/ModB" "${root}/src/test/docker_test" "${root}/build/qlib-qmod" "${root}/bin"
    : > "${root}/src/qlib/ModA.qm"
    : > "${root}/src/qlib/ModB/ModB.qm"
    : > "${root}/build/qlib-qmod/ModA.qmod"
    : > "${root}/build/qlib-qmod/ModB.qmod"
    cp "${src_script}" "${root}/src/test/docker_test/run-aot-qtests.sh"
    chmod +x "${root}/src/test/docker_test/run-aot-qtests.sh"

    # Stand-in run-qtests.sh: records the selected test list and copies the rewritten files for inspection
    cat > "${root}/src/test/docker_test/run-qtests.sh" <<'EOF'
#!/bin/bash
set -e
list=$2
cp "${list}" "${TEST_OUT_DIR}/selected.txt"
mkdir -p "${TEST_OUT_DIR}/copies"
while IFS= read -r f; do
    [ -n "${f}" ] || continue
    cp "${f}" "${TEST_OUT_DIR}/copies/$(basename "${f}")"
done < "${list}"
EOF
    chmod +x "${root}/src/test/docker_test/run-qtests.sh"

    # Stand-in qore: accepts the preflight check (qore -e ...) cleanly
    cat > "${root}/bin/qore" <<'EOF'
#!/bin/bash
exit 0
EOF
    chmod +x "${root}/bin/qore"
}

# 1. Selection and rewriting of all in-repo module loading patterns
tree="${dir}/t1"
setup_tree "${tree}"

cat > "${tree}/src/test/path-require.qtest" <<'EOF'
%modern
%requires ../qlib/ModA.qm
EOF

cat > "${tree}/src/test/prepend-single.qtest" <<'EOF'
%modern
%prepend-module-path "${SCRIPT_DIR}/../qlib"
%requires ModA
EOF

cat > "${tree}/src/test/prepend-dir.qtest" <<'EOF'
%modern
%prepend-module-path "${SCRIPT_DIR}/../qlib"
%requires ModB
EOF

cat > "${tree}/src/test/by-name-only.qtest" <<'EOF'
%modern
%requires ModA
EOF

cat > "${tree}/src/test/by-name-dir.qtest" <<'EOF'
%modern
%requires ModB
EOF

cat > "${tree}/src/test/pure-cpp.qtest" <<'EOF'
%modern
%requires xml
EOF

cat > "${tree}/src/test/stale.aot.qtest" <<'EOF'
%modern
%requires ModA
EOF

mkdir -p "${dir}/out1"
PATH="${tree}/bin:${PATH}" TEST_OUT_DIR="${dir}/out1" \
    "${tree}/src/test/docker_test/run-aot-qtests.sh" "${tree}/build" 1 > "${dir}/out.txt" 2>&1 \
    || fail "expected selection run to succeed"

selected=$(sort "${dir}/out1/selected.txt")
expected=$(printf '%s\n' \
    "test/by-name-dir.aot.qtest" \
    "test/by-name-only.aot.qtest" \
    "test/path-require.aot.qtest" \
    "test/prepend-dir.aot.qtest" \
    "test/prepend-single.aot.qtest")
if [ "${selected}" != "${expected}" ]; then
    got_flat=$(echo "${selected}" | tr '\n' ' ')
    exp_flat=$(echo "${expected}" | tr '\n' ' ')
    fail "selected list mismatch: got [${got_flat}] expected [${exp_flat}]"
fi

grep -q '^%requires ModA$' "${dir}/out1/copies/path-require.aot.qtest" \
    || fail "path-require.aot.qtest did not rewrite %requires ../qlib/ModA.qm"
if grep -q 'prepend-module-path' "${dir}/out1/copies/prepend-single.aot.qtest"; then
    fail "prepend-single.aot.qtest still contains %prepend-module-path"
fi
if grep -q 'prepend-module-path' "${dir}/out1/copies/prepend-dir.aot.qtest"; then
    fail "prepend-dir.aot.qtest still contains %prepend-module-path"
fi
grep -q '^%requires ModA$' "${dir}/out1/copies/by-name-only.aot.qtest" \
    || fail "by-name-only.aot.qtest missing %requires ModA"
grep -q '^%requires ModB$' "${dir}/out1/copies/by-name-dir.aot.qtest" \
    || fail "by-name-dir.aot.qtest missing %requires ModB"

# 2. Unrewritten %prepend-module-path variant must fail loudly
tree2="${dir}/t2"
setup_tree "${tree2}"
cat > "${tree2}/src/test/bad-prepend.qtest" <<'EOF'
%modern
%prepend-module-path "../qlib"
%requires ModA
EOF
mkdir -p "${dir}/out2"
if PATH="${tree2}/bin:${PATH}" TEST_OUT_DIR="${dir}/out2" \
        "${tree2}/src/test/docker_test/run-aot-qtests.sh" "${tree2}/build" 1 > "${dir}/out.txt" 2>&1; then
    fail "expected unrewritten %prepend-module-path \"../qlib\" to fail"
fi
grep -q 'unrewritten reference to \.\./qlib' "${dir}/out.txt" \
    || fail "missing unrewritten reference diagnostic for bad-prepend.qtest"

# 3. Unrewritten ../qlib/ reference must fail loudly
tree3="${dir}/t3"
setup_tree "${tree3}"
cat > "${tree3}/src/test/bad-path.qtest" <<'EOF'
%modern
string p = "../qlib/ModA.qm";
EOF
mkdir -p "${dir}/out3"
if PATH="${tree3}/bin:${PATH}" TEST_OUT_DIR="${dir}/out3" \
        "${tree3}/src/test/docker_test/run-aot-qtests.sh" "${tree3}/build" 1 > "${dir}/out.txt" 2>&1; then
    fail "expected unrewritten ../qlib/ reference to fail"
fi
grep -q 'unrewritten reference to \.\./qlib' "${dir}/out.txt" \
    || fail "missing unrewritten reference diagnostic for bad-path.qtest"

echo "test-run-aot-qtests.sh: all checks passed"
