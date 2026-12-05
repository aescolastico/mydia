# Download content identification implementation

1. Extend the existing ContentProbe with a typed result, container-derived video
   extensions and optional embedded identity; preserve diagnostic verdicts and
   bound subprocess time/output.
2. Identify import candidates before placement, preserving source identity and
   separating the destination name. Apply embedded episode evidence only when
   it agrees with the download's known media and episode inventory.
3. Feed candidates through the existing checkpoint, unresolved, placement and
   cleanup flow. Reuse extension recovery for manual assignments.
4. Exercise real generated extensionless/obfuscated files, ambiguous identity,
   rejected non-video, partial packs and retries; run remote devenv checks.
5. Commit and push the feature branch and integrate its delta into sandbox as a
   single commit after the acquisition-error branch.
