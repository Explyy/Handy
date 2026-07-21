#!/bin/zsh

set -euo pipefail

readonly release_tag="${1:-}"
readonly source_repo="${0:A:h:h}"
readonly installed_app="/Applications/Handy.app"
readonly app_identifier="com.pais.handy"
readonly initial_head="$(git -C "${source_repo}" rev-parse HEAD)"

update_tmp=""
update_worktree=""
staged_app=""
update_lock="${source_repo}/.git/handy-guarded-update.lock"
lock_acquired="false"

cleanup() {
  if [[ -n "${update_worktree}" && -d "${update_worktree}" ]]; then
    git -C "${source_repo}" worktree remove --force "${update_worktree}" >/dev/null 2>&1 || true
  fi
  if [[ -n "${update_tmp}" && -d "${update_tmp}" ]]; then
    rm -rf -- "${update_tmp}"
  fi
  if [[ -n "${staged_app}" && -d "${staged_app}" ]]; then
    rm -rf -- "${staged_app}"
  fi
  if [[ "${lock_acquired}" == "true" ]]; then
    rmdir -- "${update_lock}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

fail() {
  print -u2 -- "ERRORE: $1"
  exit 1
}

step() {
  print
  print -- "▶ $1"
}

[[ "$(uname -s)" == "Darwin" ]] || fail "questa pipeline richiede macOS."
[[ "${release_tag}" =~ '^v[0-9]+\.[0-9]+\.[0-9]+$' ]] || fail "release non valida: ${release_tag:-<vuota>}"
[[ -d "${source_repo}/.git" ]] || fail "checkout sorgente non trovato: ${source_repo}"
[[ -d "${installed_app}" ]] || fail "Handy installato non trovato in ${installed_app}."
mkdir "${update_lock}" 2>/dev/null || fail "un altro aggiornamento protetto è già in corso."
lock_acquired="true"
[[ -z "$(git -C "${source_repo}" status --porcelain)" ]] || fail "il repository contiene modifiche non salvate; nessun file è stato toccato."
[[ "$(git -C "${source_repo}" branch --show-current)" == codex/* ]] || fail "l'aggiornamento è consentito solo dal branch personalizzato codex/*."

step "Scarico ${release_tag} dal repository ufficiale"
git -C "${source_repo}" fetch origin "refs/tags/${release_tag}:refs/tags/${release_tag}"
git -C "${source_repo}" rev-parse --verify "${release_tag}^{commit}" >/dev/null

if git -C "${source_repo}" merge-base --is-ancestor "${release_tag}" HEAD; then
  fail "${release_tag} è già integrata in questa build."
fi

step "Simulo il merge senza modificare il branch"
merge_tree="$(git -C "${source_repo}" merge-tree --write-tree HEAD "${release_tag}")" \
  || fail "il merge presenta conflitti; serve una revisione Codex manuale."
merge_commit="$(
  print -r -- "Validate ${release_tag} against custom Handy" \
    | git -C "${source_repo}" commit-tree "${merge_tree}" -p HEAD -p "${release_tag}^{commit}"
)"

update_tmp="$(mktemp -d /private/tmp/handy-upstream-update.XXXXXX)"
update_worktree="${update_tmp}/source"
git -C "${source_repo}" worktree add --detach "${update_worktree}" "${merge_commit}" >/dev/null

step "Controllo che Apple Speech, Codex CLI e la pipeline locale siano intatti"
required_files=(
  "src-tauri/src/apple_speech.rs"
  "src-tauri/src/apple_intelligence.rs"
  "src-tauri/src/codex_cli.rs"
  "scripts/build-macos-local.sh"
  "scripts/integrate-upstream-release.sh"
)
for required_file in "${required_files[@]}"; do
  [[ -s "${update_worktree}/${required_file}" ]] || fail "personalizzazione mancante dopo il merge: ${required_file}"
done
rg -q 'supports_streaming: true' "${update_worktree}/src-tauri/src/managers/model.rs" \
  || fail "Apple Speech non risulta più abilitato allo streaming."
rg -q 'CODEX_CLI_PROVIDER_ID' "${update_worktree}/src-tauri/src/codex_cli.rs" \
  || fail "il provider Codex CLI non supera il controllo di integrità."
git -C "${update_worktree}" diff --check HEAD^1 HEAD

step "Installo le dipendenze bloccate e compilo l'interfaccia"
(
  cd "${update_worktree}"
  bun install --frozen-lockfile
  bun run build
)

step "Eseguo la suite Rust completa"
cargo test --manifest-path "${update_worktree}/src-tauri/Cargo.toml" --lib

step "Verifico lo streaming Apple Speech con audio reale sintetizzato"
speech_aiff="${update_tmp}/apple-speech.aiff"
speech_wav="${update_tmp}/apple-speech.wav"
/usr/bin/say -v Alice "Questa è una prova completa della trascrizione progressiva di Handy. Il testo deve comparire mentre sto ancora parlando." -o "${speech_aiff}"
/usr/bin/afconvert -f WAVE -d LEF32@16000 -c 1 "${speech_aiff}" "${speech_wav}"
HANDY_APPLE_SPEECH_TEST_WAV="${speech_wav}" \
  cargo test --manifest-path "${update_worktree}/src-tauri/Cargo.toml" \
  apple_speech::tests::progressive_stream_emits_text_before_finalize -- --ignored --nocapture

step "Creo e verifico la nuova app firmata"
(
  cd "${update_worktree}"
  HANDY_SOURCE_REPO_OVERRIDE="${source_repo}" bun run build:macos:local
)
built_app="${update_worktree}/src-tauri/target/release/bundle/macos/Handy.app"
[[ -d "${built_app}" ]] || fail "il bundle firmato non è stato creato."
/usr/bin/codesign --verify --deep --strict "${built_app}"

old_requirement="$(/usr/bin/codesign -d -r- "${installed_app}" 2>&1 | sed -n 's/^designated => //p')"
new_requirement="$(/usr/bin/codesign -d -r- "${built_app}" 2>&1 | sed -n 's/^designated => //p')"
[[ -n "${old_requirement}" && "${new_requirement}" == "${old_requirement}" ]] \
  || fail "la firma non coincide con l'app autorizzata; installazione annullata."
new_identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${built_app}/Contents/Info.plist")"
[[ "${new_identifier}" == "${app_identifier}" ]] || fail "bundle identifier inatteso: ${new_identifier}"

staged_app="/Applications/.Handy-verified-${release_tag}-${$}.app"
/usr/bin/ditto "${built_app}" "${staged_app}"
/usr/bin/codesign --verify --deep --strict "${staged_app}"

[[ -z "$(git -C "${source_repo}" status --porcelain)" ]] || fail "il repository è cambiato durante i test; installazione annullata."
[[ "$(git -C "${source_repo}" rev-parse HEAD)" == "${initial_head}" ]] || fail "il branch è cambiato durante i test; installazione annullata."

step "Integro ${release_tag} nel branch personalizzato"
git -C "${source_repo}" merge --no-ff "${release_tag}" -m "Merge upstream ${release_tag}"

step "Sostituisco Handy conservando firma e permessi macOS"
backup_root="${source_repo:h}/backups"
mkdir -p "${backup_root}"
backup_app="${backup_root}/Handy-before-${release_tag}-$(date +%Y%m%d-%H%M%S).app"

/usr/bin/osascript -e "tell application id \"${app_identifier}\" to quit" >/dev/null 2>&1 || true
for _ in {1..40}; do
  pgrep -x handy >/dev/null 2>&1 || break
  sleep 0.25
done

mv "${installed_app}" "${backup_app}"
if ! mv "${staged_app}" "${installed_app}"; then
  mv "${backup_app}" "${installed_app}" || true
  fail "installazione fallita; è stato tentato il ripristino della versione precedente."
fi
staged_app=""

if ! /usr/bin/codesign --verify --deep --strict "${installed_app}"; then
  rm -rf -- "${installed_app}"
  mv "${backup_app}" "${installed_app}"
  fail "verifica post-installazione fallita; la versione precedente è stata ripristinata."
fi

/usr/bin/open "${installed_app}"
print
print -- "✓ ${release_tag} integrata, verificata e installata."
print -- "✓ Backup recuperabile: ${backup_app}"
