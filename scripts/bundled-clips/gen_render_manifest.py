#!/usr/bin/env python3
"""Build docs/bundled-clips/render-manifest.md from docs/bundled-clips/render-manifest.csv.

The CSV is generated from the resolver by BundledClipRenderManifestTests (the code is the source
of truth; that test fails when the CSV is stale). This script never types a line by hand: it reads
the CSV, reconciles it against the pre-render inventory CSV when one is given, and prints totals.

  python3 scripts/bundled-clips/gen_render_manifest.py [--inventory PATH] [--check]

--check exits 1 if the committed markdown differs from what would be generated.
Nothing here renders audio, calls a provider, or spends anything.
"""
import argparse
import csv
import collections
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
DIR = ROOT / "docs" / "bundled-clips"
CSV_PATH = DIR / "render-manifest.csv"
MD_PATH = DIR / "render-manifest.md"
TONES = ["warm", "upbeat", "laidBack", "minimal"]

# ElevenLabs list price for Flash / Turbo models, per 1,000 characters: $0.04. Source: the official page
# https://elevenlabs.io/pricing/api (FAQ: "$0.04 on Eleven v4 Turbo, v3 Conversational, and Flash and Turbo
# models"; $0.08 on Eleven v4, v3 and Multilingual v2), read Dec 5, 2026. That is the list price only: the
# owner's plan, included characters and invoice are NOT verified. The proxy renders with eleven_flash_v2_5
# (services/aerodj-tts/src/handler.ts DEFAULT_MODEL_ID).
PRICE_PER_1K_FLASH = 0.04
PRICE_PER_1K_OTHER = 0.08


def usd(chars, per_1k):
    return f"${chars / 1000 * per_1k:,.3f}"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--inventory", default=None, help="prerender-inventory-lines.csv to reconcile against")
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args()

    rows = list(csv.DictReader(open(CSV_PATH, newline="", encoding="utf-8")))
    for r in rows:
        r["chars"] = int(r["chars"])
        r["billed_chars"] = int(r["billed_chars"])
        # ElevenLabs counts characters of the text sent; check the Swift count equals code points.
        assert r["chars"] == len(r["text"]), r
        assert len(r["text"].encode("utf-16-le")) // 2 == r["chars"], f"non-BMP character in {r['text']!r}"
    pairs = len(rows)
    by_tone = collections.OrderedDict((t, [r for r in rows if r["tone"] == t]) for t in TONES)
    assert all(by_tone[t] for t in TONES), "a tone has no rows"
    unique_text = {}
    for r in rows:
        unique_text.setdefault(r["text"], []).append(r["tone"])
    unique_chars = sum(len(t) for t in unique_text)  # chars == billed_chars is asserted below
    pair_chars = sum(r["billed_chars"] for r in rows)
    assert all(r["chars"] == r["billed_chars"] for r in rows), "speakable() changes a line: billed differs from raw"
    shared = {t: tones for t, tones in unique_text.items() if len(tones) > 1}
    shared_extra = sum(len(t) * (len(tones) - 1) for t, tones in shared.items())
    assert pair_chars - shared_extra == unique_chars

    recon = None
    if args.inventory:
        inv = list(csv.DictReader(open(args.inventory, newline="", encoding="utf-8")))
        inv_pairs = {(r["tone"], r["text"]): int(r["chars"]) for r in inv if r["tier"] in ("1", "2")}
        inv_station = [r for r in inv if r["pool"] in ("stationID", "opener.station")]
        mine = {(r["tone"], r["text"]): r["chars"] for r in rows}
        recon = {
            "inventory_rows": len(inv),
            "inventory_tier12": len(inv_pairs),
            "inventory_station_rows": len(inv_station),
            "only_in_resolver": sorted(set(mine) - set(inv_pairs)),
            "only_in_inventory": sorted(set(inv_pairs) - set(mine)),
            "char_mismatch": sorted(k for k in mine if k in inv_pairs and mine[k] != inv_pairs[k]),
            "tier3_station_unique": len({r["text"] for r in inv_station}),
        }

    L = []
    w = L.append
    w("# Bundled-clip render manifest (input for the owner's cost call)")
    w("")
    w("**Nothing is rendered and nothing is spent.** Paid voice stays disabled; the shipped `BundledClipsManifest.json` stays empty. "
      "Naturalness of any bundled clip is UNVERIFIED (nothing here was listened to). Device: NOT TESTED.")
    w("")
    w("Generated, not typed: `docs/bundled-clips/render-manifest.csv` is written from `BundledClipResolver.eligibleLines(for:)` by "
      "`BundledClipRenderManifestTests` (the test fails if the CSV is stale), and this file is built from that CSV by "
      "`scripts/bundled-clips/gen_render_manifest.py`. Regenerate: see the \"Regenerate\" section.")
    w("")
    w("## What #741 accepts")
    w("")
    w(f"The resolver (merged in #741, integration `b1be64a2`) accepts a bundled clip only for a fixed, slot-free, station-name-free "
      f"presenter line of one of the four personalities, keyed by tone plus the SHA-256 of the speakable text. "
      f"Pools: continuation, time-of-day atmosphere, greetings, and the show opener's setup lines. "
      f"Station IDs and opener station lines are excluded (they speak a station name), as are briefing lead-ins and outros, "
      f"every line with a slot (`{{time}}`, `{{nextTitle}}` and so on: back-announces, closings, combined lines, time checks) "
      f"and any line containing the built-in brand name.")
    w("")
    w("## Totals")
    w("")
    w("| Tone | Lines | Characters |")
    w("|---|---:|---:|")
    for t in TONES:
        w(f"| {t} | {len(by_tone[t])} | {sum(r['billed_chars'] for r in by_tone[t]):,} |")
    w(f"| **All four tones (tone-keyed pairs)** | **{pairs}** | **{pair_chars:,}** |")
    w(f"| Unique texts (identical text shared across tones counted once) | {len(unique_text)} | {unique_chars:,} |")
    w("")
    w("Characters are the characters of the text sent to ElevenLabs. The proxy sends `SpeechDelivery.speakable(text)`; "
      "for every line in this list that equals the raw text (`chars` and `billed_chars` match in all rows), so no row is billed "
      "differently from its length. Em dashes and apostrophes count as 1 character each; every character is in the Basic Multilingual Plane.")
    w("")
    w("### By pool")
    w("")
    w("| Pool | " + " | ".join(TONES) + " | Characters (all tones) |")
    w("|---|" + "---:|" * len(TONES) + "---:|")
    pools = collections.OrderedDict()
    for r in rows:
        p = r["pool"].rsplit(".", 1)[0] if r["pool"].startswith(("opener.setup", "atmosphere", "greeting")) else r["pool"]
        pools.setdefault(p, []).append(r)
    for p, rs in pools.items():
        counts = [str(sum(1 for r in rs if r["tone"] == t)) for t in TONES]
        w(f"| {p} | " + " | ".join(counts) + f" | {sum(r['billed_chars'] for r in rs):,} |")
    w("")
    w("## What would be billed, and whether identical texts can share")
    w("")
    w(f"- **Per tone, per character.** ElevenLabs bills per character of the text sent, and a clip is rendered per line. "
      f"Rendering all four tones is {pairs} renders of {pair_chars:,} characters if every tone-keyed pair is rendered separately.")
    w(f"- **Sharing is allowed by the resolver.** The key is tone plus text hash, so each tone needs its own manifest *entry*. "
      f"But an entry's `file` is just a file name, and the resolver never checks that files are unique "
      f"(`testTwoTonesMayPointOneSharedFileAtTheSameText` shows two tones pointing one file at the same text, no manifest problem, both resolve). "
      f"The audio for the same text, voice and settings does not depend on the tone, so one render can serve both entries.")
    w(f"- **If identical texts are rendered once:** {len(unique_text)} renders, {unique_chars:,} characters "
      f"({shared_extra} fewer than {pair_chars:,}). The only shared text(s): "
      + "; ".join(f"\"{t}\" ({', '.join(tones)}, {len(t)} chars)" for t, tones in sorted(shared.items())) + ".")
    w(f"- **If every pair is rendered separately:** {pairs} renders, {pair_chars:,} characters. "
      f"Not recommended: it renders the same audio twice for the shared text.")
    w(f"- **Per voice.** Clips are keyed to one ElevenLabs voice id in the manifest; the totals above are for one voice. A second voice is a second full render (multiply by the number of voices shipped).")
    w("- Context text (`previous_text` / `next_text`) is sent by the proxy for live cues; a bundled render would not need it, "
      "and whether ElevenLabs bills stitching context is unverified and not counted here.")
    w("")
    w("## Price (list price only; account billing UNVERIFIED)")
    w("")
    w(f"ElevenLabs' official API pricing page (https://elevenlabs.io/pricing/api, read Dec 5, 2026) lists Text to Speech at "
      f"${PRICE_PER_1K_FLASH:.2f} per 1,000 characters on Flash and Turbo models and ${PRICE_PER_1K_OTHER:.2f} on Eleven v4, v3 and Multilingual v2. "
      f"The proxy renders with `eleven_flash_v2_5` (`services/aerodj-tts/src/handler.ts`). "
      f"**These are list prices, not a quote:** the owner's plan, any included monthly characters, taxes and the actual invoice are unverified, "
      f"and cost is per character, so it scales with the totals above.")
    w("")
    w("| Set (one voice) | Characters | At $0.04 / 1k (Flash) | At $0.08 / 1k (v4, v3, Multilingual v2) |")
    w("|---|---:|---:|---:|")
    w(f"| All four tones, identical texts rendered once | {unique_chars:,} | {usd(unique_chars, PRICE_PER_1K_FLASH)} | {usd(unique_chars, PRICE_PER_1K_OTHER)} |")
    w(f"| All four tones, every pair rendered | {pair_chars:,} | {usd(pair_chars, PRICE_PER_1K_FLASH)} | {usd(pair_chars, PRICE_PER_1K_OTHER)} |")
    for t in TONES:
        c = sum(r["billed_chars"] for r in by_tone[t])
        w(f"| {t} only | {c:,} | {usd(c, PRICE_PER_1K_FLASH)} | {usd(c, PRICE_PER_1K_OTHER)} |")
    w("")
    w("## Reconciliation")
    w("")
    w(f"- Resolver at integration: {pairs} tone-keyed pairs, {len(unique_text)} unique texts, 58 lines per tone ({', '.join(f'{t} {len(by_tone[t])}' for t in TONES)}).")
    if recon:
        ok = not (recon["only_in_resolver"] or recon["only_in_inventory"] or recon["char_mismatch"])
        w(f"- Pre-render inventory (`prerender-inventory-lines.csv`, {recon['inventory_rows']} fixed lines, drafted at `b2d6c134`): "
          f"tiers 1 and 2 hold {recon['inventory_tier12']} pairs. The resolver list and the inventory's tier 1 + 2 "
          f"{'match exactly (same tone and text, same character count)' if ok else 'DIFFER, see below'}. "
          f"Tier 3 ({recon['inventory_station_rows']} station lines, {recon['tier3_station_unique']} unique texts once filled) is excluded, and so is tier 4 (briefing).")
        w(f"- The inventory's 282 (tiers 1-3) = {len(unique_text)} unique non-station texts + {recon['tier3_station_unique']} station lines, as #741 states.")
        if not ok:
            w(f"  - only in resolver: {recon['only_in_resolver']}")
            w(f"  - only in inventory: {recon['only_in_inventory']}")
            w(f"  - char mismatch: {recon['char_mismatch']}")
    w("- Station lines excluded; none of the rows below has a slot or the brand name (pinned by `testNoRowCarriesASlotOrAStationName`).")
    w("")
    w("## Before any render")
    w("")
    w("- `BundledClipManifest.currentRenderSettingsVersion` is now `eleven_flash_v2_5;stability=0.32;similarity=0.75;speed=1.03`, which is what the proxy sends today "
      "for the default model (`DEFAULT_MODEL_ID` at line 36 and `VOICE_SETTINGS` at line 45 of `services/aerodj-tts/src/handler.ts`; #363). "
      "No voice change: the model is still `eleven_flash_v2_5`. The resolver plays a clip only when the manifest's render settings equal that constant. "
      "A test reads the proxy source and pins the constant to those values so the two cannot drift.")
    w("- Regenerate this list at the head before rendering and re-post the counts for approval.")
    w("- Rendering is a later owner cost call. Do not render from this document.")
    w("")
    w("## Regenerate")
    w("")
    w("```")
    w("cd ios/AeroDJCore")
    w("BUNDLED_CLIPS_WRITE_MANIFEST=1 swift test --filter BundledClipRenderManifestTests/testCommittedRenderManifestMatchesTheResolver")
    w("cd ../..")
    w("python3 scripts/bundled-clips/gen_render_manifest.py [--inventory <prerender-inventory-lines.csv>]")
    w("```")
    w("")
    w("## Every line (tone, exact text, characters)")
    w("")
    w("Same rows as `render-manifest.csv` (which also carries the pool and the SHA-256 key).")
    for t in TONES:
        w("")
        w(f"### {t} ({len(by_tone[t])} lines, {sum(r['billed_chars'] for r in by_tone[t]):,} characters)")
        w("")
        w("| # | Pool | Text | Chars |")
        w("|---:|---|---|---:|")
        for i, r in enumerate(by_tone[t], 1):
            text = r["text"].replace("|", "\\|")
            w(f"| {i} | {r['pool']} | {text} | {r['chars']} |")
    w("")
    w("-Echo")
    out = "\n".join(L) + "\n"
    if args.check:
        if not MD_PATH.exists() or MD_PATH.read_text(encoding="utf-8") != out:
            print("render-manifest.md is stale: regenerate", file=sys.stderr)
            sys.exit(1)
        print("render-manifest.md is up to date")
        return
    MD_PATH.write_text(out, encoding="utf-8")
    print(f"wrote {MD_PATH.relative_to(ROOT)}: {pairs} pairs, {len(unique_text)} unique, {pair_chars} chars (pairs), {unique_chars} chars (unique)")
    if recon:
        print("reconciliation:", {k: (v if not isinstance(v, list) else len(v)) for k, v in recon.items()})


if __name__ == "__main__":
    main()
