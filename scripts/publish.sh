#!/usr/bin/env bash
set -euo pipefail

asset=build/Cage-Lite-macOS-arm64.zip
notes=build/notes.md
test -s "$asset"
digest=$(shasum -a 256 "$asset" | cut -d ' ' -f1)
footer() {
    printf '\nmacOS 14+ · Apple 芯片 · 沙箱版（临时签名，未公证，不含系统扩展）\n\n'
    printf '构建提交 %s\n\nSHA-256  `%s`\n' "$GITHUB_SHA" "$digest"
}

if [[ $GITHUB_EVENT_NAME == workflow_dispatch ]]; then
    printf '手动构建的测试版，下次成功构建时将覆盖。\n' > "$notes"
    footer >> "$notes"
    title="Cage Lite Preview · ${GITHUB_SHA:0:8}"
    if git show-ref --quiet --verify refs/tags/preview; then
        # Never repurpose a stable release or an unrelated bare tag.
        [[ $(gh release view preview --json isPrerelease --jq .isPrerelease) == true ]] || { echo "Refusing to replace a non-preview release" >&2; exit 1; }
        gh release upload preview "$asset" --clobber
        gh api --method PATCH "repos/$GITHUB_REPOSITORY/git/refs/tags/preview" \
            -f sha="$GITHUB_SHA" -F force=true --silent
        gh release edit preview --prerelease --latest=false --title "$title" --notes-file "$notes"
    else
        gh release create preview "$asset" --target "$GITHUB_SHA" --prerelease --latest=false \
            --title "$title" --notes-file "$notes"
    fi
    exit 0
fi

tag=$GITHUB_REF_NAME
[[ $GITHUB_EVENT_NAME == push && $tag =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid release tag" >&2; exit 1; }
[[ $(git rev-parse "refs/tags/$tag^{commit}") == "$GITHUB_SHA" ]] || { echo "Release tag moved" >&2; exit 1; }
version=${tag#v}

# Prefer a curated section. Otherwise collect changes since the previous version reachable from this tag.
awk -v section="[$version]" '/^## / { active = ($2 == section); next } active' CHANGELOG.md > "$notes"
if ! grep -q '[^[:space:]]' "$notes"; then
    previous=$(git tag --merged "$GITHUB_SHA" |
        awk '/^v?[0-9]+\.[0-9]+\.[0-9]+$/ { print substr($0, 1 + ($0 ~ /^v/)), $0 }' |
        sort -V | awk -v version="$version" '$1 == version {exit} {prev = $2} END {print prev}')
    git log --no-merges --format='- %s (%h)' "${previous:+$previous..}$GITHUB_SHA" \
        -- . ':(exclude)CHANGELOG.md' > "$notes"
    if [[ ! -s $notes ]]; then printf '%s\n' "- Cage Lite $version" > "$notes"; fi
    {
        head -n 1 CHANGELOG.md
        printf '\n## [%s]\n\n' "$version"
        cat "$notes"
        tail -n +2 CHANGELOG.md
    } > build/changelog.md
    mv build/changelog.md CHANGELOG.md
    git add CHANGELOG.md
    git -c user.name='github-actions[bot]' \
        -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
        commit -m "docs: update changelog for $tag" -- CHANGELOG.md
    git push origin HEAD:main
fi

footer >> "$notes"
gh release create "$tag" "$asset" --verify-tag --title "Cage Lite $version" --notes-file "$notes"
