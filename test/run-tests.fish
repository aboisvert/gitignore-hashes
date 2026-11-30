#!/usr/bin/env fish
#
# Integration tests for gitignore-hashes. Creates temp repos and exercises the
# engine end-to-end. Run with:  fish test/run-tests.fish
#
# Engine under test defaults to ./bin/gitignore-hashes.fish; override with
# GITIGNORE_HASHES_ENGINE.

set -l here (path dirname (status filename))
set -l root (path resolve "$here/..")
set -l engine "$root/bin/gitignore-hashes.fish"
if set -q GITIGNORE_HASHES_ENGINE
    set engine $GITIGNORE_HASHES_ENGINE
end

# All git commands go through `command git` on purpose: tests must exercise the
# real git even when the fish git wrapper happens to be loaded in this shell.
set -g pass 0
set -g fail 0

function ok --argument-names name
    set -g pass (math $pass + 1)
    echo "  ok  $name"
end

function no --argument-names name detail
    set -g fail (math $fail + 1)
    echo "FAIL  $name — $detail"
end

function assert --argument-names name cond detail
    if test "$cond" = true
        ok $name
    else
        no $name $detail
    end
end

# Create a fresh repo in a fresh temp dir; echo its path.
function newrepo
    set -l d (mktemp -d)
    pushd $d >/dev/null
    command git init -q
    mkdir -p .git/info
    command git config user.email test@example.com
    command git config user.name test
    echo seed > seed.txt
    command git add seed.txt
    command git commit -qm init
    printf '# gitignore-hashes v1\n' > .gitignore-hashes
    echo $d
end

function cleanup --argument-names d
    popd >/dev/null 2>&1
    rm -rf $d
end

function hashof --argument-names path
    command git hash-object --no-filters -- $path 2>/dev/null
end

function write-entry --argument-names path hashspec
    echo "$path $hashspec" >> .gitignore-hashes
end

function hprefix --argument-names hexhash
    set -l len (string length -- $hexhash)
    if test $len -eq 64
        echo "sha256:$hexhash"
    else
        echo "sha1:$hexhash"
    end
end

echo "Testing engine: $engine"
echo ""

# ---------------------------------------------------------------------------
# 1. recognized hash -> ignored; drift -> untracked + stderr report
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hello > local.yml
    write-entry local.yml (hprefix (hashof local.yml))
    fish $engine refresh 2>/dev/null
    set -l porcelain (command git status --porcelain=v1 | string match -r 'local.yml')
    assert '1a recognized file is not untracked' (test -z "$porcelain"; and echo true; or echo false) "porcelain: $porcelain"
    set -l ignored (command git status --porcelain=v1 --ignored=matching | string match -r '^!! local.yml')
    assert '1b recognized file shows as ignored' (test -n "$ignored"; and echo true; or echo false) "ignored: $ignored"

    echo changed > local.yml
    set -l driftout (fish $engine refresh 2>&1 1>/dev/null)
    assert '1c drift reported on stderr' (string match -q '*Unrecognized versions*' $driftout; and echo true; or echo false) "drift: $driftout"
    set -l porcelain2 (command git status --porcelain=v1 | string match -r '^\?\? local.yml')
    assert '1d drifted file shows as untracked' (test -n "$porcelain2"; and echo true; or echo false) "porcelain: $porcelain2"
    set -l stdout (fish $engine refresh 2>/dev/null)
    assert '1e drift keeps stdout clean' (test -z "$stdout"; and echo true; or echo false) "stdout: $stdout"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 2. two approved hashes both accepted
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo version-one > multi.yml
    set -l h1 (hprefix (hashof multi.yml))
    echo version-two > multi.yml
    set -l h2 (hprefix (hashof multi.yml))
    write-entry multi.yml $h1
    write-entry multi.yml $h2
    fish $engine refresh 2>/dev/null
    set -l p (command git status --porcelain=v1 | string match -r 'multi.yml')
    assert '2a second approved version ignored' (test -z "$p"; and echo true; or echo false) "porcelain: $p"
    echo version-one > multi.yml
    fish $engine refresh 2>/dev/null
    set -l p2 (command git status --porcelain=v1 | string match -r 'multi.yml')
    assert '2b first approved version ignored' (test -z "$p2"; and echo true; or echo false) "porcelain: $p2"
    echo version-three > multi.yml
    fish $engine refresh 2>/dev/null
    set -l p3 (command git status --porcelain=v1 | string match -r '^\?\? multi.yml')
    assert '2c unknown version untracked' (test -n "$p3"; and echo true; or echo false) "porcelain: $p3"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 3. commit safety: add -A respects excludes; add -f blocked by pre-commit
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hello > guarded.yml
    write-entry guarded.yml (hprefix (hashof guarded.yml))
    fish $engine refresh 2>/dev/null
    command git add -A
    set -l staged (command git diff --cached --name-only)
    assert '3a add -A does not stage ignored file' (not string match -q 'guarded.yml' $staged; and echo true; or echo false) "staged: $staged"
    command git reset -q
    echo drift > guarded.yml
    fish $engine refresh 2>/dev/null
    command git add -f guarded.yml
    set -l pc "$root/templates/hooks/pre-commit"
    set -l commitout (fish $pc 2>&1)
    set -l commitrc $status
    assert '3b pre-commit rejects listed path' (test $commitrc -ne 0; and echo true; or echo false) "rc=$commitrc out=$commitout"
    assert '3c pre-commit names the path' (string match -q '*guarded.yml*' $commitout; and echo true; or echo false) "out=$commitout"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 4. worktree: git shares info/exclude via --git-common-dir; the engine must
#    resolve the path with `git rev-parse --git-path` so it works from a
#    linked worktree at all (hardcoded .git/info/exclude would break).
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    set -l wt (path dirname $d)/wt-(path basename $d)
    command git worktree add -q $wt 2>/dev/null
    if test $status -eq 0
        pushd $wt >/dev/null
        # Worktree does not share the uncommitted manifest; copy it in.
        cp "$d/.gitignore-hashes" .gitignore-hashes
        echo hello > wtlocal.yml
        write-entry wtlocal.yml (hprefix (hashof wtlocal.yml))
        fish $engine refresh 2>/dev/null
        set -l resolved_exclude (command git rev-parse --git-path info/exclude)
        assert '4a worktree refresh resolves shared exclude' (grep -q 'wtlocal.yml' $resolved_exclude 2>/dev/null; and echo true; or echo false) "exclude=$resolved_exclude"
        set -l p (command git status --porcelain=v1 | string match -r 'wtlocal.yml')
        assert '4b worktree file ignored' (test -z "$p"; and echo true; or echo false) "porcelain=$p"
        popd >/dev/null
    else
        no '4 worktree setup' 'could not create worktree'
    end
    cleanup $d
    rm -rf $wt
end

# ---------------------------------------------------------------------------
# 5. manual info/exclude lines survive refresh
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo 'my-manual-rule' >> .git/info/exclude
    echo hello > keep.yml
    write-entry keep.yml (hprefix (hashof keep.yml))
    fish $engine refresh 2>/dev/null
    assert '5a manual line preserved' (grep -q 'my-manual-rule' .git/info/exclude; and echo true; or echo false) 'exclude lost manual line'
    assert '5b generated block present' (grep -q 'gitignore-hashes (generated' .git/info/exclude; and echo true; or echo false) 'no block'
    # idempotency: refresh again, block must not duplicate
    fish $engine refresh 2>/dev/null
    set -l begins (grep -c '^# >>> gitignore-hashes' .git/info/exclude 2>/dev/null)
    assert '5c block not duplicated' (test "$begins" -eq 1; and echo true; or echo false) "begins=$begins"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 6. tracked path refused by add and by refresh validation
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo trackeddata > tracked.yml
    command git add tracked.yml
    command git commit -qm tracked
    set -l addout (fish $engine add tracked.yml 2>&1)
    set -l addrc $status
    assert '6a add refuses tracked path' (test $addrc -ne 0; and echo true; or echo false) "rc=$addrc out=$addout"
    # put a tracked path in the manifest manually; refresh should refuse
    echo 'tracked.yml sha1:0000000000000000000000000000000000000000' >> .gitignore-hashes
    set -l refreshout (fish $engine refresh 2>&1)
    set -l refrc $status
    assert '6b refresh rejects tracked path' (test $refrc -ne 0; and echo true; or echo false) "rc=$refrc out=$refreshout"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 7. --no-filters: clean filter does not change hash
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    printf '*.yml filter=upper\n' > .gitattributes
    command git config filter.upper.clean 'tr a-z A-Z'
    echo hello > filtered.yml
    set -l h_raw (command git hash-object --no-filters -- filtered.yml)
    set -l h_filtered (command git hash-object -- filtered.yml)
    assert '7a clean filter changes default hash' (test "$h_raw" != "$h_filtered"; and echo true; or echo false) "raw=$h_raw filtered=$h_filtered"
    write-entry filtered.yml (hprefix $h_raw)
    fish $engine refresh 2>/dev/null
    set -l p (command git status --porcelain=v1 | string match -r 'filtered.yml')
    assert '7b no-filters hash accepted' (test -z "$p"; and echo true; or echo false) "porcelain=$p"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 8. malformed manifest -> error, no exclude write
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo 'not-a-valid-line' >> .gitignore-hashes
    set -l before (cat .git/info/exclude)
    set -l out (fish $engine refresh 2>&1)
    set -l rc $status
    assert '8a malformed manifest fails' (test $rc -ne 0; and echo true; or echo false) "rc=$rc out=$out"
    set -l after (cat .git/info/exclude)
    assert '8b exclude unchanged on error' (test "$before" = "$after"; and echo true; or echo false) 'exclude was modified'
    cleanup $d
end

# ---------------------------------------------------------------------------
# 9. concurrent refresh does not corrupt block
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hello > concurrent.yml
    write-entry concurrent.yml (hprefix (hashof concurrent.yml))
    fish $engine refresh 2>/dev/null
    for i in (seq 1 8)
        fish $engine refresh 2>/dev/null &
    end
    wait
    set -l begins (grep -c '^# >>> gitignore-hashes' .git/info/exclude 2>/dev/null)
    set -l ends (grep -c '^# <<< gitignore-hashes' .git/info/exclude 2>/dev/null)
    assert '9a single block after concurrent refresh' (test "$begins" -eq 1 -a "$ends" -eq 1; and echo true; or echo false) "begins=$begins ends=$ends"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 10. symlink hashes to link target
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    printf 'target-content\n' > target
    ln -s target symlink.yml
    set -l h (hprefix (hashof symlink.yml))
    write-entry symlink.yml $h
    fish $engine refresh 2>/dev/null
    set -l p (command git status --porcelain=v1 | string match -r 'symlink.yml')
    assert '10a symlink accepted by target hash' (test -z "$p"; and echo true; or echo false) "porcelain=$p"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 11. add / remove (basic single path)
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo pinned > pinned.yml
    set -l out (fish $engine add pinned.yml 2>&1)
    set -l rc $status
    assert '11a add reports success' (test $rc -eq 0; and string match -q '*added: pinned.yml*' $out; and echo true; or echo false) "rc=$rc out=$out"
    assert '11b add writes entry' (grep -q '^pinned.yml sha' .gitignore-hashes; and echo true; or echo false) "manifest="(cat .gitignore-hashes)
    set -l p (command git status --porcelain=v1 | string match -r 'pinned.yml')
    assert '11c added file ignored' (test -z "$p"; and echo true; or echo false) "porcelain=$p"
    fish $engine add pinned.yml >/dev/null 2>&1
    set -l count (grep -c '^pinned.yml ' .gitignore-hashes)
    assert '11d add is idempotent' (test "$count" -eq 1; and echo true; or echo false) "count=$count"
    fish $engine remove pinned.yml >/dev/null 2>&1
    assert '11e remove drops entry' (not grep -q '^pinned.yml' .gitignore-hashes; and echo true; or echo false) 'entry remained'
    set -l p2 (command git status --porcelain=v1 | string match -r '^\?\? pinned.yml')
    assert '11f removed file reappears' (test -n "$p2"; and echo true; or echo false) "porcelain=$p2"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 12. hash prefix validation (sha256 length, bad hex)
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo 'bad.yml sha256:nothex' >> .gitignore-hashes
    set -l out (fish $engine refresh 2>&1)
    set -l rc $status
    assert '12a bad sha256 rejected' (test $rc -ne 0; and string match -q '*invalid sha256*' $out; and echo true; or echo false) "rc=$rc out=$out"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 13. pre-commit: multi-file commit must still block a listed path
#     (regression for the -z / NUL-splitting bypass)
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo SECRET > secret.env
    write-entry secret.env (hprefix (hashof secret.env))
    echo harmless > aaa.txt
    # aaa.txt sorts first; the listed path is second.
    command git add aaa.txt secret.env
    set -l out (fish $root/templates/hooks/pre-commit 2>&1)
    set -l rc $status
    assert '13a multi-file commit blocks listed path' (test $rc -ne 0; and echo true; or echo false) "rc=$rc out=$out"
    assert '13b blocked path is named' (string match -q '*secret.env*' $out; and echo true; or echo false) "out=$out"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 14. pre-commit allows a commit with no listed path staged
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo SECRET > secret.env
    write-entry secret.env (hprefix (hashof secret.env))
    echo harmless > aaa.txt
    command git add aaa.txt
    fish $root/templates/hooks/pre-commit 2>/dev/null
    set -l rc $status
    assert '14a pre-commit allows unrelated commit' (test $rc -eq 0; and echo true; or echo false) "rc=$rc"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 15. post-merge / post-checkout hooks refresh the exclude block
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hello > h.yml
    write-entry h.yml (hprefix (hashof h.yml))
    for hook in post-merge post-checkout post-rewrite
        # Reset the block, then let the hook regenerate it.
        printf '' > .git/info/exclude
        env GITIGNORE_HASHES_ENGINE=$engine fish $root/templates/hooks/$hook 2>/dev/null
        set -l p (command git status --porcelain=v1 | string match -r 'h.yml')
        assert "15 $hook refresh hides approved file" (test -z "$p"; and echo true; or echo false) "porcelain=$p"
    end
    cleanup $d
end

# ---------------------------------------------------------------------------
# 16. --fail-on-drift exits 2; --drift-to-stdout prints to stdout
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hello > f.yml
    write-entry f.yml (hprefix (hashof f.yml))
    fish $engine refresh 2>/dev/null
    echo changed > f.yml
    fish $engine refresh --fail-on-drift 2>/dev/null
    assert '16a --fail-on-drift exits 2' (test $status -eq 2; and echo true; or echo false) "rc=$status"
    set -l out (fish $engine refresh --drift-to-stdout 2>/dev/null)
    assert '16b --drift-to-stdout writes to stdout' (string match -q '*Unrecognized versions*' $out; and echo true; or echo false) "out=$out"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 17. status reports MATCH then DRIFT
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hello > s.yml
    write-entry s.yml (hprefix (hashof s.yml))
    fish $engine refresh 2>/dev/null
    set -l out1 (fish $engine status 2>&1)
    assert '17a status reports MATCH' (string match -q '*s.yml: MATCH*' $out1; and echo true; or echo false) "out=$out1"
    echo changed > s.yml
    set -l out2 (fish $engine status 2>&1)
    assert '17b status reports DRIFT' (string match -q '*s.yml: DRIFT*' $out2; and echo true; or echo false) "out=$out2"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 18. inline comments in the manifest are accepted
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hello > c.yml
    echo "c.yml "(hprefix (hashof c.yml))"  # local override" >> .gitignore-hashes
    fish $engine refresh 2>/dev/null
    set -l p (command git status --porcelain=v1 | string match -r 'c.yml')
    assert '18a inline-comment entry accepted' (test -z "$p"; and echo true; or echo false) "porcelain=$p"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 19. empty manifest clears the block (documented: nothing hidden)
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hello > e.yml
    write-entry e.yml (hprefix (hashof e.yml))
    fish $engine refresh 2>/dev/null
    : > .gitignore-hashes
    fish $engine refresh 2>/dev/null
    set -l rc $status
    set -l body (sed -n '/^# >>> gitignore-hashes/,/^# <<< gitignore-hashes/p' .git/info/exclude | grep -v '^#')
    assert '19a empty manifest refresh succeeds' (test $rc -eq 0; and echo true; or echo false) "rc=$rc"
    assert '19b empty manifest clears entries' (test -z "$body"; and echo true; or echo false) "body=$body"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 20. duplicate manifest entries are collapsed
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hello > dup.yml
    set -l h (hprefix (hashof dup.yml))
    write-entry dup.yml $h
    write-entry dup.yml $h
    set -l out (fish $engine status 2>&1)
    assert '20a duplicate entries collapse to one' (string match -q '*approved: 1 hashes*' $out; and echo true; or echo false) "out=$out"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 21. add into a pre-existing 0-byte manifest adds the header
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    : > .gitignore-hashes
    echo hello > p.yml
    fish $engine add p.yml 2>/dev/null
    set -l rc $status
    assert '21a add into empty manifest succeeds' (test $rc -eq 0; and echo true; or echo false) "rc=$rc"
    assert '21b header present after add' (grep -q '^# gitignore-hashes v1' .gitignore-hashes; and echo true; or echo false) "manifest="(cat .gitignore-hashes)
    fish $engine refresh 2>/dev/null
    assert '21c refresh works after add' (test $status -eq 0; and echo true; or echo false) "rc=$status"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 22. gitignore metacharacters in paths are rejected
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo hi > 'a[b].yml'
    set -l out (fish $engine add 'a[b].yml' 2>&1)
    set -l rc $status
    assert '22a metachar path rejected by add' (test $rc -ne 0; and string match -q '*metacharacter*' $out; and echo true; or echo false) "rc=$rc out=$out"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 23. installer/uninstaller in an isolated HOME
# ---------------------------------------------------------------------------
begin
    set -l fakehome (mktemp -d)
    mkdir -p "$fakehome/.config/fish/functions"
    env HOME=$fakehome fish $root/install.fish >/dev/null 2>&1
    set -l installed ok
    for rel in .local/share/gitignore-hashes/bin/gitignore-hashes.fish \
            .local/bin/gitignore-hashes \
            .config/fish/functions/git.fish \
            .config/fish/functions/gh:engine-path.fish \
            .config/fish/functions/gh:run-engine.fish \
            .config/fish/functions/git-hashes-add.fish \
            .config/fish/functions/git-hashes-remove.fish \
            .git-template/hooks/pre-commit \
            .git-template/hooks/_refresh.fish
        test -e "$fakehome/$rel"; or set installed missing
    end
    assert '23a installer creates all files' (test "$installed" = ok; and echo true; or echo false) "state=$installed"
    assert '23a2 installer symlink points at engine' (test (path resolve "$fakehome/.local/bin/gitignore-hashes") = (path resolve "$fakehome/.local/share/gitignore-hashes/bin/gitignore-hashes.fish"); and echo true; or echo false) 'symlink target mismatch'
    env HOME=$fakehome fish $root/uninstall.fish >/dev/null 2>&1
    assert '23b uninstaller removes fish functions' (not test -e "$fakehome/.config/fish/functions/git.fish"; and echo true; or echo false) 'git.fish remained'
    assert '23c uninstaller removes engine' (not test -e "$fakehome/.local/share/gitignore-hashes/bin/gitignore-hashes.fish"; and echo true; or echo false) 'engine remained'
    assert '23d uninstaller removes symlink' (not test -e "$fakehome/.local/bin/gitignore-hashes"; and echo true; or echo false) 'symlink remained'
    rm -rf $fakehome
end

# ---------------------------------------------------------------------------
# 24. add: several files in one call, duplicate args collapse
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo one > a.yml
    echo two > b.yml
    set -l out (fish $engine add a.yml b.yml ./a.yml 2>&1)
    set -l rc $status
    assert '24a multi-file add succeeds' (test $rc -eq 0; and echo true; or echo false) "rc=$rc out=$out"
    set -l n (grep -c '^[ab].yml ' .gitignore-hashes)
    assert '24b one line per file' (test "$n" -eq 2; and echo true; or echo false) "n=$n"
    assert '24c summary printed' (string match -q '*add: 2 added, 0 already approved, 0 updated, 0 replaced, 0 errors*' $out; and echo true; or echo false) "out=$out"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 25. add drifted file: append keeps old hash; --replace keeps only current
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo v1 > d.yml
    fish $engine add d.yml >/dev/null 2>&1
    set -l h1 (hashof d.yml)
    echo v2 > d.yml
    set -l out (fish $engine add d.yml 2>&1)
    set -l n (grep -c '^d.yml ' .gitignore-hashes)
    assert '25a drifted add appends' (test "$n" -eq 2; and string match -q '*updated: d.yml*' $out; and echo true; or echo false) "n=$n out=$out"
    echo v1 > d.yml
    set -l p (command git status --porcelain=v1 | string match -r 'd.yml')
    fish $engine refresh 2>/dev/null
    set -l p (command git status --porcelain=v1 | string match -r 'd.yml')
    assert '25b old version still approved' (test -z "$p"; and echo true; or echo false) "porcelain=$p"
    echo v2 > d.yml
    set -l out2 (fish $engine add --replace d.yml 2>&1)
    set -l n2 (grep -c '^d.yml ' .gitignore-hashes)
    assert '25c --replace leaves one entry' (test "$n2" -eq 1; and string match -q '*replaced: d.yml*' $out2; and echo true; or echo false) "n=$n2 out=$out2"
    echo v1 > d.yml
    fish $engine refresh 2>/dev/null
    set -l p2 (command git status --porcelain=v1 | string match -r '^\?\? d.yml')
    assert '25d replaced old version shows as drift' (test -n "$p2"; and echo true; or echo false) "porcelain=$p2"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 26. mixed batch: good path added, bad paths reported, exit 1
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo ok > good.yml
    set -l out (fish $engine add good.yml missing.yml seed.txt 2>&1)
    set -l rc $status
    assert '26a mixed batch exits 1' (test $rc -eq 1; and echo true; or echo false) "rc=$rc"
    assert '26b valid path still added' (grep -q '^good.yml ' .gitignore-hashes; and echo true; or echo false) "out=$out"
    assert '26c missing reported' (string match -q '*missing.yml does not exist*' $out; and echo true; or echo false) "out=$out"
    assert '26d tracked reported' (string match -q '*seed.txt is tracked*' $out; and echo true; or echo false) "out=$out"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 27. directory expansion
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    mkdir -p cfg/sub empty
    echo a > cfg/a.yml
    echo b > cfg/sub/b.yml
    echo skip > cfg/skip.log
    echo '*.log' > .gitignore
    set -l out (fish $engine add cfg 2>&1)
    assert '27a nested files added' (grep -q '^cfg/a.yml ' .gitignore-hashes; and grep -q '^cfg/sub/b.yml ' .gitignore-hashes; and echo true; or echo false) "out=$out"
    assert '27b gitignored file skipped' (not grep -q 'skip.log' .gitignore-hashes; and echo true; or echo false) 'skip.log added'
    echo a2 > cfg/a.yml
    fish $engine add --replace cfg >/dev/null 2>&1
    set -l n (grep -c '^cfg/a.yml ' .gitignore-hashes)
    assert '27c hidden manifest file included on re-add' (test "$n" -eq 1; and grep -q (hashof cfg/a.yml) .gitignore-hashes; and echo true; or echo false) "n=$n"
    set -l eout (fish $engine add empty 2>&1)
    set -l erc $status
    assert '27d empty directory errors' (test $erc -eq 1; and string match -q '*no files matched: empty*' $eout; and echo true; or echo false) "rc=$erc out=$eout"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 28. ordinary .gitignore match warns but still adds
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo '*.log' > .gitignore
    echo x > noisy.log
    set -l out (fish $engine add noisy.log 2>&1)
    assert '28a redundant ignore warns' (string match -q '*ordinary ignore rule*' $out; and echo true; or echo false) "out=$out"
    assert '28b still added' (grep -q '^noisy.log ' .gitignore-hashes; and echo true; or echo false) 'not added'
    cleanup $d
end

# ---------------------------------------------------------------------------
# 29. subdirectory cwd stores repo-relative path; -- allows dashed names
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    mkdir sub
    echo s > sub/s.yml
    echo dash > -dash.yml
    pushd sub >/dev/null
    fish $engine add s.yml ../-dash.yml >/dev/null 2>&1
    fish $engine add -- ../-dash.yml >/dev/null 2>&1
    popd >/dev/null
    assert '29a cwd-relative stored root-relative' (grep -q '^sub/s.yml ' .gitignore-hashes; and echo true; or echo false) "manifest="(cat .gitignore-hashes)
    assert '29b -- allows dash path' (grep -q '^-dash.yml ' .gitignore-hashes; and echo true; or echo false) "manifest="(cat .gitignore-hashes)
    cleanup $d
end

# ---------------------------------------------------------------------------
# 30. --dry-run and --quiet
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo dr > dry.yml
    set -l before (cat .gitignore-hashes)
    set -l out (fish $engine add --dry-run dry.yml 2>&1)
    set -l after (cat .gitignore-hashes)
    assert '30a dry-run leaves manifest' (test "$before" = "$after"; and string match -q '*would added: dry.yml*' $out; and echo true; or echo false) "out=$out"
    set -l q (fish $engine add --quiet dry.yml 2>&1)
    assert '30b quiet prints nothing' (test -z "$q"; and grep -q '^dry.yml ' .gitignore-hashes; and echo true; or echo false) "q=$q"
    cleanup $d
end

# ---------------------------------------------------------------------------
# 31. remove: multiple paths, absent path warns, comments preserved
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    echo 1 > r1.yml
    echo 2 > r2.yml
    fish $engine add r1.yml r2.yml >/dev/null 2>&1
    echo '# keep me' >> .gitignore-hashes
    set -l out (fish $engine remove r1.yml r2.yml nope.yml 2>&1)
    set -l rc $status
    assert '31a remove multiple' (not grep -q '^r[12].yml' .gitignore-hashes; and test $rc -eq 0; and echo true; or echo false) "rc=$rc out=$out"
    assert '31b absent path warns' (string match -q '*not in manifest: nope.yml*' $out; and echo true; or echo false) "out=$out"
    assert '31c comments preserved' (grep -q '# keep me' .gitignore-hashes; and echo true; or echo false) 'comment lost'
    cleanup $d
end

# ---------------------------------------------------------------------------
# 32. pin / unpin are gone
# ---------------------------------------------------------------------------
begin
    set -l d (newrepo)
    fish $engine pin x >/dev/null 2>&1
    set -l prc $status
    fish $engine unpin x >/dev/null 2>&1
    set -l urc $status
    assert '32a pin/unpin rejected' (test $prc -eq 1 -a $urc -eq 1; and echo true; or echo false) "prc=$prc urc=$urc"
    assert '32b old functions removed' (not test -e "$root/fish/functions/git-pin.fish"; and not test -e "$root/fish/functions/git-unpin.fish"; and echo true; or echo false) 'old files exist'
    cleanup $d
end

echo ""
echo "Results: $pass passed, $fail failed"
if test $fail -gt 0
    exit 1
end
exit 0
