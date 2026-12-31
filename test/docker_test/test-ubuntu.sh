#!/bin/bash

set -e
set -x

# qtest (default): build the module and run the Qore test files against the module sources
# qtest-aot: build the module and run the Qore test files against the AOT-compiled modules of the build
# (both run QTEST_JOBS test files at a time, by default as many as the container's CPUs: see cpu-jobs.sh)
# valgrind: build the module and run its native Qore test files under valgrind
# python-shard: build the module and run shard $CI_NODE_INDEX of $CI_NODE_TOTAL of the Python WSDL/SOAP suite,
# PYTHON_JOBS test modules at a time (by default half the container's CPUs, rounded up; see run-python-suite.sh)
# python-verify: check the combined results of all Python suite shards
MODE=${1:-qtest}
case "${MODE}" in
    qtest|qtest-aot|valgrind|python-shard|python-verify) ;;
    *) echo "unknown mode: ${MODE}" >&2; exit 2 ;;
esac

ENV_FILE=/tmp/env.sh

. ${ENV_FILE}

# setup MODULE_SRC_DIR env var
cwd=`pwd`
if [ -z "${MODULE_SRC_DIR}" ]; then
    if [ -e "$cwd/qlib/WSDL.qm" ] || [ -e "$cwd/src/xml-module.cpp" ]; then
        MODULE_SRC_DIR=$cwd
    else
        MODULE_SRC_DIR=$WORKDIR/module-xml
    fi
fi
echo "export MODULE_SRC_DIR=${MODULE_SRC_DIR}" >> ${ENV_FILE}

echo "export QORE_UID=999" >> ${ENV_FILE}
echo "export QORE_GID=999" >> ${ENV_FILE}

. ${ENV_FILE}

export MAKE_JOBS=4

if [ "${MODE}" != "qtest" ] && [ "${MODE}" != "qtest-aot" ]; then
    # lxml is the Python suite's only package outside the standard library: the pinned, hash-checked wheel
    # (test/wsdl-interop/requirements.txt), whose bundled libxml2 is the suite's second independent validator
    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends python3-venv
    python3 -m venv ${MODULE_SRC_DIR}/test/wsdl-interop/.venv
    ${MODULE_SRC_DIR}/test/wsdl-interop/.venv/bin/pip install --disable-pip-version-check --only-binary=:all: --require-hashes \
        -r ${MODULE_SRC_DIR}/test/wsdl-interop/requirements.txt
fi

if [ "${MODE}" = "valgrind" ]; then
    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends valgrind
    # valgrind follows the child qore processes of xml-numeric-locale.qtest (see run-valgrind-qtests.sh), whose
    # results the test checks only with a locale with a decimal comma: as in the qtest mode below, the test fails
    # instead of skipping without one, so that the check of the children cannot be skipped unnoticed
    export QORE_XML_REQUIRE_NUMERIC_LOCALE=1
fi

if [ "${MODE}" = "qtest" ]; then
    # the litmus WebDAV compliance suite; the test fails instead of skipping without it here (Alpine has no package)
    apt-get update && DEBIAN_FRONTEND=noninteractive apt-get -y install --no-install-recommends litmus
    export QORE_XML_REQUIRE_LITMUS=1
    # xml-numeric-locale.qtest builds a preloaded library with cc and a locale with a decimal comma with localedef,
    # which this image has: the check of the floats in that locale fails instead of skipping here (qore#8649); musl
    # (Alpine) has no such locale, so it skips there
    export QORE_XML_REQUIRE_NUMERIC_LOCALE=1
fi

if [ "${MODE}" = "python-verify" ]; then
    exec ${MODULE_SRC_DIR}/test/docker_test/run-python-suite.sh verify
fi

# build module and install
echo && echo "-- building module-xml --"
export MODULE_BUILD_DIR=${MODULE_SRC_DIR}/build-debug
mkdir -p ${MODULE_BUILD_DIR}
cd ${MODULE_BUILD_DIR}
cmake .. -DCMAKE_BUILD_TYPE=Debug -DCMAKE_INSTALL_PREFIX=${INSTALL_PREFIX}
make -j${MAKE_JOBS}
make install

if [ "${MODE}" = "qtest" ]; then
    # build documentation (one job per pipeline)
    echo && echo "-- building docs --"
    make -j${MAKE_JOBS} docs
fi

# Verify that source-owned provider presentation catalogs match this checkout.
${MODULE_SRC_DIR}/test/docker_test/check-i18n.sh

# add Qore user and group
groupadd -o -g ${QORE_GID} qore
useradd -o -m -d /home/qore -u ${QORE_UID} -g ${QORE_GID} qore

# own everything by the qore user
chown -R qore:qore ${MODULE_SRC_DIR}

export QORE_MODULE_DIR=${MODULE_SRC_DIR}/qlib:${MODULE_BUILD_DIR}:${QORE_MODULE_DIR}
# the tests must load the modules that this job built, not the copies that the image already has
${MODULE_SRC_DIR}/test/docker_test/check-loaded-modules.sh ${MODULE_BUILD_DIR} gosu qore:qore

if [ "${MODE}" = "python-shard" ]; then
    exec ${MODULE_SRC_DIR}/test/docker_test/run-python-suite.sh shard
fi

if [ "${MODE}" = "valgrind" ]; then
    exec ${MODULE_SRC_DIR}/test/docker_test/run-valgrind-qtests.sh ${MAKE_JOBS} gosu qore:qore
fi

# the parallel test runner itself (about 7 s)
${MODULE_SRC_DIR}/test/docker_test/test-run-qtests.sh
# the AOT test selector and rewriter (about 1 s)
${MODULE_SRC_DIR}/test/docker_test/test-run-aot-qtests.sh
# the report checks and results of the valgrind runner, with each awk the image has (about 2 s each), as root and as
# the test user, as the check of a report without read permission runs only for a user other than root
${MODULE_SRC_DIR}/test/docker_test/test-run-valgrind-qtests.sh
gosu qore:qore ${MODULE_SRC_DIR}/test/docker_test/test-run-valgrind-qtests.sh
# the tree-already-tested check of develop pipelines (about 4 s)
${MODULE_SRC_DIR}/test/docker_test/test-tree-already-tested.sh
python3 "$MODULE_SRC_DIR/test/test_connection_option_labels.py"
# the valgrind paths of partial pipelines cover what the valgrind tests load and read (about 1 s)
python3 -W error ${MODULE_SRC_DIR}/test/docker_test/test-change-rules.py

# the number of test files to run at a time
QTEST_JOBS=${QTEST_JOBS:-$(${MODULE_SRC_DIR}/test/docker_test/cpu-jobs.sh)}

if [ "${MODE}" = "qtest-aot" ]; then
    # run the tests against the AOT-compiled modules of this build
    exec ${MODULE_SRC_DIR}/test/docker_test/run-aot-qtests.sh ${MODULE_BUILD_DIR} ${QTEST_JOBS} gosu qore:qore
fi

# run the tests against the module sources
cd ${MODULE_SRC_DIR}
ls test/*.qtest | grep -v '\.aot\.qtest$' > /tmp/qtests.txt
rc=0
${MODULE_SRC_DIR}/test/docker_test/run-qtests.sh ${QTEST_JOBS} /tmp/qtests.txt gosu qore:qore || rc=1

# ... and they still load the modules that this job built once the tests have run
${MODULE_SRC_DIR}/test/docker_test/check-loaded-modules.sh ${MODULE_BUILD_DIR} gosu qore:qore || rc=1
exit ${rc}
