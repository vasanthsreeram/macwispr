#!/usr/bin/env bash
# build.sh <folder>: the reference programs, made from 1.4's own sources.
#   hudref      frame by frame; hudlive   as shipped, for timing; sparkref  particles with set time and dice
set -euo pipefail
cd "$(dirname "$0")"
W="$1" SRC="$(cd ../../../Sources && pwd)"
mkdir -p "$W/src"
# Only what makes a run repeatable is changed: random numbers, the clock, and where the pictures go.
perl -0pe 's/(?:Float|Double)?\.random\(in: 0\.\.\.\(2 \* \.pi\)\)/Dice.f(0, 2 * Float.pi)/g; s/(Float|Double)\.random\(in: ([-\d.]+?)\.\.\.([-\d.]+?)\)/Dice.f($1($2), $1($3))/g; s/\.random\(in: ([-\d.]+?)\.\.\.([-\d.]+?)\)/Dice.f($1, $2)/g;
  s/Array\(points\.shuffled\(\)\.prefix\(limit\)\)/Dice.pick(points, limit)/; s/CACurrentMediaTime\(\)/Clock.now/g;
  s/let drawable = layer\.nextDrawable\(\)/let drawable = Target.next(layer.device!)/; s/commands\.present\(drawable\)\s+commands\.commit\(\)/commands.commit(); commands.waitUntilCompleted(); drawable.save()/;
  s/area = wanted\.integral/area = Target.area/; s/panel\.orderFrontRegardless\(\)//g; s/guard link == nil, let view/guard false, let view/; s/\@objc private func tick/\@objc func tick/' \
  "$SRC/ParticleTextOverlay.swift" > "$W/src/Overlay.swift"
perl -0pe 's/(        for i in displayed\.indices \{)/        Log.add("ease \\(displayed.count)")\n$1/' "$SRC/ListeningHUDController.swift" > "$W/src/HUD.swift"
! grep -nE 'random\(|shuffled|nextDrawable' "$W/src/Overlay.swift"
grep -q 'Log.add("ease' "$W/src/HUD.swift"
F=(-O -swift-version 5 -suppress-warnings)
swiftc "${F[@]}" "$W/src/HUD.swift" "$W/src/Overlay.swift" seeded.swift stubs.swift main.swift -o "$W/hudref" & A=$!
swiftc "${F[@]}" "$SRC/ListeningHUDController.swift" "$SRC/ParticleTextOverlay.swift" stubs.swift main.swift -o "$W/hudlive" & B=$!
cp sparks.swift "$W/src/main.swift"
swiftc "${F[@]}" "$W/src/Overlay.swift" seeded.swift "$W/src/main.swift" -o "$W/sparkref" & C=$!
wait $A; wait $B; wait $C
ls -la "$W/hudref" "$W/hudlive" "$W/sparkref"
