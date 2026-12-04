{
  nixpkgs,
  system,
  ...
}:
let
  pkgs = nixpkgs.legacyPackages.${system};
in
pkgs.runCommand "scan-plaintext-secrets-check"
  {
    src = ../../.;
    nativeBuildInputs = with pkgs; [
      bash
      coreutils
      git
    ];
  }
  ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"
    export GIT_CONFIG_NOSYSTEM=1

    scan="$src/scripts/scan-plaintext-secrets.sh"

    new_fixture() {
      mkdir -p "$TMPDIR/fixture-$1"
      cd "$TMPDIR/fixture-$1"
      git init -q
    }

    # Construct the fake key at runtime so the source file itself does not
    # match the AKIA pattern and trigger the pre-commit secrets scan.
    fake_key="$(printf 'AKIA%s' '0123456789ABCDEF')"

    # 1. Plaintext secret in a tracked file → exit 1
    new_fixture plain-secret
    printf 'api_key = "%s"\n' "$fake_key" > secret.txt
    git add secret.txt
    if bash "$scan"; then
      echo "expected exit 1 for plaintext secret" >&2
      exit 1
    fi

    # 2. Path covered by .plaintext-secrets-allowlist → exit 0
    echo "secret.txt" > .plaintext-secrets-allowlist
    bash "$scan" || { echo "expected exit 0 when path is allowlisted" >&2; exit 1; }

    # 3. .enc and .age files are skipped regardless of content → exit 0
    new_fixture encrypted
    printf 'api_key = "%s"\n' "$fake_key" > secret.enc
    printf 'api_key = "%s"\n' "$fake_key" > secret.age
    git add secret.enc secret.age
    bash "$scan" || { echo "expected exit 0 for .enc/.age files" >&2; exit 1; }

    # 4. SOPS-formatted YAML under hosts/*/secrets/ → exit 0
    new_fixture sops-yaml
    mkdir -p hosts/main/secrets
    cat > hosts/main/secrets/data.yaml <<'YAML'
    service_password: ENC[AES256_GCM,data:example,iv:example,tag:example,type:str]
    sops:
      age: []
      mac: ENC[AES256_GCM,data:example,iv:example,tag:example,type:str]
      version: 3.13.0
    YAML
    git add hosts/main/secrets/data.yaml
    bash "$scan" || { echo "expected exit 0 for SOPS-managed YAML" >&2; exit 1; }

    # 5. Non-SOPS file under hosts/*/secrets/ → exit 1 (invalid file type)
    new_fixture invalid-secrets
    mkdir -p hosts/main/secrets
    printf 'plain content\n' > hosts/main/secrets/plain.txt
    git add hosts/main/secrets/plain.txt
    if bash "$scan"; then
      echo "expected exit 1 for non-SOPS file in secrets dir" >&2
      exit 1
    fi

    # --staged mode (the pre-commit hook) checks the index copy, not the file.
    # 6. Staged secret whose working-tree copy is already clean → exit 1
    new_fixture staged-secret
    printf 'api_key = "%s"\n' "$fake_key" > secret.txt
    git add secret.txt
    printf 'clean\n' > secret.txt
    if bash "$scan" --staged secret.txt; then
      echo "expected exit 1 for a staged plaintext secret" >&2
      exit 1
    fi

    # 7. An allowlist entry counts only once it is staged
    echo "secret.txt" > .plaintext-secrets-allowlist
    if bash "$scan" --staged secret.txt; then
      echo "expected exit 1 while the allowlist entry is unstaged" >&2
      exit 1
    fi
    git add .plaintext-secrets-allowlist
    bash "$scan" --staged secret.txt || { echo "expected exit 0 with a staged allowlist entry" >&2; exit 1; }

    # 8. A path with no index copy (deleted) is skipped → exit 0
    bash "$scan" --staged gone.txt || { echo "expected exit 0 for an unstaged path" >&2; exit 1; }

    # 9. A match early in a large staged file still fails: grep -q stops
    #    reading early, which must not be mistaken for "no match".
    new_fixture staged-large
    { printf 'api_key = "%s"\n' "$fake_key"; head -c 1048576 /dev/zero | tr '\0' 'x'; echo; } > big.txt
    git add big.txt
    if bash "$scan" --staged big.txt; then
      echo "expected exit 1 for a secret at the top of a large staged file" >&2
      exit 1
    fi

    # 10. Non-SOPS staged file under hosts/*/secrets/ → exit 1
    new_fixture staged-invalid-secrets
    mkdir -p hosts/main/secrets
    printf 'plain content\n' > hosts/main/secrets/plain.txt
    git add hosts/main/secrets/plain.txt
    if bash "$scan" --staged hosts/main/secrets/plain.txt; then
      echo "expected exit 1 for a staged non-SOPS file in secrets dir" >&2
      exit 1
    fi

    # 11. A tracked file whose name Git quotes (non-ASCII) is still scanned
    new_fixture non-ascii-name
    printf 'api_key = "%s"\n' "$fake_key" > "$(printf 'caf\303\251.txt')"
    git add -A
    if bash "$scan"; then
      echo "expected exit 1 for a secret in a non-ASCII file name" >&2
      exit 1
    fi

    # 12. A tracked file that cannot be read fails the scan, not passes it
    new_fixture unreadable
    printf 'clean\n' > locked.txt
    git add locked.txt
    chmod 000 locked.txt
    if bash "$scan"; then
      echo "expected exit 1 for an unreadable tracked file" >&2
      exit 1
    fi
    chmod 644 locked.txt

    # 13. A file named "-" is read as a file, and the files after it still are
    new_fixture dash-name
    printf 'clean\n' > ./-
    printf 'api_key = "%s"\n' "$fake_key" > z-secret.txt
    git add -A
    if bash "$scan"; then
      echo "expected exit 1 for a secret listed after a file named -" >&2
      exit 1
    fi

    # 14. A broken index fails the scan instead of listing nothing
    new_fixture broken-index
    printf 'clean\n' > a.txt
    git add a.txt
    printf 'garbage' > .git/index
    if bash "$scan" 2>/dev/null; then
      echo "expected exit 1 when git ls-files fails" >&2
      exit 1
    fi

    touch "$out"
  ''
