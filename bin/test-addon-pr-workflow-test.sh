#!/bin/bash

WORKFLOW_FILES="./.github/workflows/test-addon-pr.yaml ./.github/workflows/test-addon.yaml ./.github/workflows/cancel-stale-testgrid-runs.yaml"

testRunBlocksDoNotInterpolateStepsOrEventOutputsDirectly() {
    local file
    for file in ${WORKFLOW_FILES}; do
        local offenders
        offenders="$(awk '
            /^[[:space:]]*run: \|/ { inrun=1; indent=-1; next }
            inrun {
                if (indent < 0) {
                    match($0, /^[[:space:]]*/)
                    indent = RLENGTH
                }
                line_indent_match = match($0, /^[[:space:]]*/)
                line_indent = RLENGTH
                if ($0 !~ /^[[:space:]]*$/ && line_indent < indent) {
                    inrun = 0
                    next
                }
                print
            }
        ' "${file}" | grep -E '\$\{\{[[:space:]]*(steps\.|github\.event\.)')"

        assertEquals "found unsafe \${{ steps.*/github.event.* }} interpolation inside a run: block in ${file}: ${offenders}" \
            "" "${offenders}"
    done
}

testPostCommentJobSkipsWhenTestAddonsIsCancelled() {
    local if_line
    if_line="$(awk '/^  post-comment:/{found=1} found && /^    if:/{print; exit}' ./.github/workflows/test-addon-pr.yaml)"

    local excludes_cancelled=0
    printf '%s' "${if_line}" | grep -qF "needs.test-addons.result != 'cancelled'" && excludes_cancelled=1

    assertEquals "post-comment job's if: must exclude a cancelled test-addons result, got: ${if_line}" \
        1 "${excludes_cancelled}"
}

testExistingStickyCommentFetchIsScopedToBotAuthor() {
    local jq_line
    jq_line="$(grep -A10 "Fetch existing sticky comment" ./.github/workflows/test-addon-pr.yaml | grep -- '--jq')"

    local found=0
    printf '%s' "${jq_line}" | grep -qF 'select(.user.login == "github-actions[bot]")' && found=1

    assertEquals "jq filter for the existing sticky comment must select the bot's own comments only, got: ${jq_line}" \
        1 "${found}"
}

testCancelWorkflowMatchesAddonRunPrefix() {
    local prefix
    # Subshell: the script sets -eo pipefail when sourced.
    # shellcheck source=addon-has-changes-matrix.sh
    prefix="$(. ./bin/addon-has-changes-matrix.sh; PR_HEAD_SHA="abcdef1234567890" GITHUB_REF="refs/pull/6176/merge" addon_run_prefix)"
    assertEquals "cancel-stale-testgrid-runs.yaml assumes this prefix format" "pr-6176-abcdef1" "${prefix}"

    local found=0
    # shellcheck disable=SC2016
    grep -qF '"pr-${PR_NUMBER}-${head:0:7}-"' ./.github/workflows/cancel-stale-testgrid-runs.yaml && found=1
    assertEquals "cancel-stale-testgrid-runs.yaml must build the current-commit prefix like addon_run_prefix" 1 "${found}"
}

testCancelWorkflowCancelsRemainingRunsAndFailsWhenOneCancelFails() {
    local tmp
    tmp="$(mktemp -d)"
    # The step's run: block, dedented.
    awk '/^        run: \|/{inrun=1; next} inrun{sub(/^          /, ""); print}' \
        ./.github/workflows/cancel-stale-testgrid-runs.yaml > "${tmp}/step.sh"

    # Stubs: jq passes the listing through; the first run's cancel fails.
    mkdir "${tmp}/bin"
    printf '#!/bin/sh\necho abcdef1234567890\n' > "${tmp}/bin/gh"
    printf '#!/bin/sh\ncat\n' > "${tmp}/bin/jq"
    cat > "${tmp}/bin/curl" <<EOF
#!/bin/sh
case "\$*" in
  *"/runs?"*) printf 'pr-1-0000000-a\npr-1-1111111-b\n' ;;
  *pr-1-0000000-a/cancel*) echo "\$*" >> "${tmp}/cancelled"; exit 22 ;;
  *) echo "\$*" >> "${tmp}/cancelled" ;;
esac
EOF
    chmod +x "${tmp}/bin/"*

    local status=0
    PATH="${tmp}/bin:${PATH}" PR_NUMBER=1 GITHUB_REPOSITORY=o/r bash "${tmp}/step.sh" > /dev/null || status=$?

    assertEquals "the step must fail when a cancel fails" 1 "${status}"
    assertEquals "the step must still cancel the runs after a failed cancel" 2 "$(wc -l < "${tmp}/cancelled" | tr -d ' ')"
    rm -rf "${tmp}"
}

# shellcheck source=/dev/null
. shunit2
