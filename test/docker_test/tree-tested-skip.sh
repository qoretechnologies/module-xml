#!/bin/sh
# -*- mode: sh -*-
# Copyright (C) 2026 Qore Technologies, s.r.o.
#
# Sourced first by every job of the test pipeline (before anything is built, tested or reported): when the
# tree-already-tested job found that this commit's tree already passed CI (QORE_TREE_TESTED_IN, see
# tree-already-tested.sh), the job reports success to GitHub under its own status context, pointing to the pipeline
# that passed the tree, and ends at once.  Otherwise nothing happens.  It is sourced, so its "exit" ends the job's
# script.
#
# The jobs run in the child pipeline (.gitlab/ci/module-xml.yml), which receives QORE_TREE_TESTED_IN from the trigger
# job of .gitlab-ci.yml.  Where the tree-already-tested job did not run (any pipeline but develop's), the trigger job
# may pass the unexpanded reference instead of a value, so only a pipeline ID (a number) ends the job.

case "${QORE_TREE_TESTED_IN:-}" in
    ""|*[!0-9]*) ;;
    *)
        tested_url="${CI_PROJECT_URL}/-/pipelines/${QORE_TREE_TESTED_IN}"
        echo "this tree already passed in pipeline ${QORE_TREE_TESTED_IN} (commit ${QORE_TREE_TESTED_SHA:-?}):"
        echo "  ${tested_url}"
        echo "nothing to do"
        if [ -n "${GITHUB_ACCESS_TOKEN:-}" ] && [ -n "${STATUS_CONTEXT:-}" ]; then
            set +x
            curl -s --max-time 30 "https://api.github.com/repos/qoretechnologies/${REPO_NAME}/statuses/${CI_COMMIT_SHA}" \
                -X POST --oauth2-bearer "${GITHUB_ACCESS_TOKEN}" -H "Content-Type: application/json" \
                -d "{\"state\": \"success\", \"context\": \"${STATUS_CONTEXT}\", \"description\": \"tree tested in pipeline ${QORE_TREE_TESTED_IN}\", \"target_url\": \"${tested_url}\"}" \
                > /dev/null || true
        fi
        # tells the job's after_script (.report in .gitlab/ci/module-xml.yml) that the status is posted
        : > .tree-tested-skip
        exit 0
        ;;
esac
