# Bundled-clip render manifest (input for the owner's cost call)

**Nothing is rendered and nothing is spent.** Paid voice stays disabled; the shipped `BundledClipsManifest.json` stays empty. Naturalness of any bundled clip is UNVERIFIED (nothing here was listened to). Device: NOT TESTED.

Generated, not typed: `docs/bundled-clips/render-manifest.csv` is written from `BundledClipResolver.eligibleLines(for:)` by `BundledClipRenderManifestTests` (the test fails if the CSV is stale), and this file is built from that CSV by `scripts/bundled-clips/gen_render_manifest.py`. Regenerate: see the "Regenerate" section.

## What #741 accepts

The resolver (merged in #741, integration `b1be64a2`) accepts a bundled clip only for a fixed, slot-free, station-name-free presenter line of one of the four personalities, keyed by tone plus the SHA-256 of the speakable text. Pools: continuation, time-of-day atmosphere, greetings, and the show opener's setup lines. Station IDs and opener station lines are excluded (they speak a station name), as are briefing lead-ins and outros, every line with a slot (`{time}`, `{nextTitle}` and so on: back-announces, closings, combined lines, time checks) and any line containing the built-in brand name.

## Totals

| Tone | Lines | Characters |
|---|---:|---:|
| warm | 58 | 1,740 |
| upbeat | 58 | 1,706 |
| laidBack | 58 | 1,616 |
| minimal | 58 | 899 |
| **All four tones (tone-keyed pairs)** | **232** | **5,961** |
| Unique texts (identical text shared across tones counted once) | 231 | 5,948 |

Characters are the characters of the text sent to ElevenLabs. The proxy sends `SpeechDelivery.speakable(text)`; for every line in this list that equals the raw text (`chars` and `billed_chars` match in all rows), so no row is billed differently from its length. Em dashes and apostrophes count as 1 character each; every character is in the Basic Multilingual Plane.

### By pool

| Pool | warm | upbeat | laidBack | minimal | Characters (all tones) |
|---|---:|---:|---:|---:|---:|
| continuation | 8 | 8 | 8 | 8 | 614 |
| atmosphere | 20 | 20 | 20 | 20 | 1,721 |
| greeting | 15 | 15 | 15 | 15 | 1,211 |
| opener.setup | 15 | 15 | 15 | 15 | 2,415 |

## What would be billed, and whether identical texts can share

- **Per tone, per character.** ElevenLabs bills per character of the text sent, and a clip is rendered per line. Rendering all four tones is 232 renders of 5,961 characters if every tone-keyed pair is rendered separately.
- **Sharing is allowed by the resolver.** The key is tone plus text hash, so each tone needs its own manifest *entry*. But an entry's `file` is just a file name, and the resolver never checks that files are unique (`testTwoTonesMayPointOneSharedFileAtTheSameText` shows two tones pointing one file at the same text, no manifest problem, both resolve). The audio for the same text, voice and settings does not depend on the tone, so one render can serve both entries.
- **If identical texts are rendered once:** 231 renders, 5,948 characters (13 fewer than 5,961). The only shared text(s): "Evening, all." (upbeat, minimal, 13 chars).
- **If every pair is rendered separately:** 232 renders, 5,961 characters. Not recommended: it renders the same audio twice for the shared text.
- **Per voice.** Clips are keyed to one ElevenLabs voice id in the manifest; the totals above are for one voice. A second voice is a second full render (multiply by the number of voices shipped).
- Context text (`previous_text` / `next_text`) is sent by the proxy for live cues; a bundled render would not need it, and whether ElevenLabs bills stitching context is unverified and not counted here.

## Price (list price only; account billing UNVERIFIED)

ElevenLabs' official API pricing page (https://elevenlabs.io/pricing/api, read Dec 5, 2026) lists Text to Speech at $0.04 per 1,000 characters on Flash and Turbo models and $0.08 on Eleven v4, v3 and Multilingual v2. The proxy renders with `eleven_flash_v2_5` (`services/aerodj-tts/src/handler.ts`). **These are list prices, not a quote:** the owner's plan, any included monthly characters, taxes and the actual invoice are unverified, and cost is per character, so it scales with the totals above.

| Set (one voice) | Characters | At $0.04 / 1k (Flash) | At $0.08 / 1k (v4, v3, Multilingual v2) |
|---|---:|---:|---:|
| All four tones, identical texts rendered once | 5,948 | $0.238 | $0.476 |
| All four tones, every pair rendered | 5,961 | $0.238 | $0.477 |
| warm only | 1,740 | $0.070 | $0.139 |
| upbeat only | 1,706 | $0.068 | $0.136 |
| laidBack only | 1,616 | $0.065 | $0.129 |
| minimal only | 899 | $0.036 | $0.072 |

## Reconciliation

- Resolver at integration: 232 tone-keyed pairs, 231 unique texts, 58 lines per tone (warm 58, upbeat 58, laidBack 58, minimal 58).
- Pre-render inventory (`prerender-inventory-lines.csv`, 347 fixed lines, drafted at `b2d6c134`): tiers 1 and 2 hold 232 pairs. The resolver list and the inventory's tier 1 + 2 match exactly (same tone and text, same character count). Tier 3 (51 station lines, 51 unique texts once filled) is excluded, and so is tier 4 (briefing).
- The inventory's 282 (tiers 1-3) = 231 unique non-station texts + 51 station lines, as #741 states.
- Station lines excluded; none of the rows below has a slot or the brand name (pinned by `testNoRowCarriesASlotOrAStationName`).

## Before any render

- `BundledClipManifest.currentRenderSettingsVersion` is now `eleven_flash_v2_5;stability=0.32;similarity=0.75;speed=1.03`, which is what the proxy sends today for the default model (`DEFAULT_MODEL_ID` at line 36 and `VOICE_SETTINGS` at line 45 of `services/aerodj-tts/src/handler.ts`; #363). No voice change: the model is still `eleven_flash_v2_5`. The resolver plays a clip only when the manifest's render settings equal that constant. A test reads the proxy source and pins the constant to those values so the two cannot drift.
- Regenerate this list at the head before rendering and re-post the counts for approval.
- Rendering is a later owner cost call. Do not render from this document.

## Regenerate

```
cd ios/AeroDJCore
BUNDLED_CLIPS_WRITE_MANIFEST=1 swift test --filter BundledClipRenderManifestTests/testCommittedRenderManifestMatchesTheResolver
cd ../..
python3 scripts/bundled-clips/gen_render_manifest.py [--inventory <prerender-inventory-lines.csv>]
```

## Every line (tone, exact text, characters)

Same rows as `render-manifest.csv` (which also carries the pool and the SHA-256 key).

### warm (58 lines, 1,740 characters)

| # | Pool | Text | Chars |
|---:|---|---|---:|
| 1 | continuation | There's more on the way. | 24 |
| 2 | continuation | Stay right there. | 17 |
| 3 | continuation | We'll keep it rolling. | 22 |
| 4 | continuation | Thanks for hanging out. | 23 |
| 5 | continuation | Okay, let's keep going. | 23 |
| 6 | continuation | We've got plenty more. | 22 |
| 7 | continuation | Don't go anywhere. | 18 |
| 8 | continuation | Lots more music ahead. | 22 |
| 9 | atmosphere.earlyMorning | Quiet start. No rush at all. | 28 |
| 10 | atmosphere.earlyMorning | Early one, huh? We'll take it slow. | 35 |
| 11 | atmosphere.earlyMorning | It's still pretty early out there. | 34 |
| 12 | atmosphere.earlyMorning | Day's just getting going. | 25 |
| 13 | atmosphere.morning | It's a nice steady morning. | 27 |
| 14 | atmosphere.morning | Morning's rolling along. | 24 |
| 15 | atmosphere.morning | Take your time, there's no rush. | 32 |
| 16 | atmosphere.morning | We'll keep the morning moving. | 30 |
| 17 | atmosphere.afternoon | Ah, the afternoon stretch. | 26 |
| 18 | atmosphere.afternoon | Afternoon's cruising along. | 27 |
| 19 | atmosphere.afternoon | We'll keep the afternoon going. | 31 |
| 20 | atmosphere.afternoon | It's the afternoon. Keep it easy. | 33 |
| 21 | atmosphere.evening | Evening's settling in. | 22 |
| 22 | atmosphere.evening | We're winding down now. No rush. | 32 |
| 23 | atmosphere.evening | Kick back, it's evening. | 24 |
| 24 | atmosphere.evening | Evening. Go ahead and take a breath. | 36 |
| 25 | atmosphere.lateNight | It's late. Quiet stretch now. | 29 |
| 26 | atmosphere.lateNight | Still up? Glad you're here. | 27 |
| 27 | atmosphere.lateNight | Night owls, this one's yours. | 29 |
| 28 | atmosphere.lateNight | Late one. We'll keep it low. | 28 |
| 29 | greeting.earlyMorning | Early start today. | 18 |
| 30 | greeting.earlyMorning | Morning, early riser. | 21 |
| 31 | greeting.earlyMorning | Up early? Good. | 15 |
| 32 | greeting.morning | Good morning. | 13 |
| 33 | greeting.morning | Morning — let's ease into it. | 29 |
| 34 | greeting.morning | Hey, good morning. | 18 |
| 35 | greeting.afternoon | Good afternoon. | 15 |
| 36 | greeting.afternoon | Afternoon. Pull up a chair. | 27 |
| 37 | greeting.afternoon | Hey there, good afternoon. | 26 |
| 38 | greeting.evening | Good evening. | 13 |
| 39 | greeting.evening | Evening. Glad you found us. | 27 |
| 40 | greeting.evening | Hey, good evening. | 18 |
| 41 | greeting.lateNight | Late one tonight. | 17 |
| 42 | greeting.lateNight | Still up? Good. | 15 |
| 43 | greeting.lateNight | Hey, night owl. | 15 |
| 44 | opener.setup.earlyMorning | No rush this early. Let the music do the work. | 46 |
| 45 | opener.setup.earlyMorning | Day's barely started. We'll take it one song at a time. | 55 |
| 46 | opener.setup.earlyMorning | Quiet start, so we'll keep it gentle for a bit. | 47 |
| 47 | opener.setup.morning | Let's get the morning going with some good music. | 49 |
| 48 | opener.setup.morning | Grab a coffee if you've got one. Songs are lined up. | 52 |
| 49 | opener.setup.morning | Whatever the morning's got, the music's covered. | 48 |
| 50 | opener.setup.afternoon | Let's keep the afternoon rolling, one song at a time. | 53 |
| 51 | opener.setup.afternoon | Take a breather. We've got the music. | 37 |
| 52 | opener.setup.afternoon | Kick back for a bit. We'll handle the tunes. | 44 |
| 53 | opener.setup.evening | Time to unwind. We'll keep it easy from here. | 45 |
| 54 | opener.setup.evening | Put your feet up and let the evening play out. | 46 |
| 55 | opener.setup.evening | Evening's here. Let's make it a good one. | 41 |
| 56 | opener.setup.lateNight | It's late, so we'll keep it low and easy. | 41 |
| 57 | opener.setup.lateNight | Night owls, we'll keep you company for a while. | 47 |
| 58 | opener.setup.lateNight | World's gone quiet. Stick around, the music's on us. | 52 |

### upbeat (58 lines, 1,706 characters)

| # | Pool | Text | Chars |
|---:|---|---|---:|
| 1 | continuation | Lots more where that came from. | 31 |
| 2 | continuation | Keep it right here. | 19 |
| 3 | continuation | We're on a roll. | 16 |
| 4 | continuation | Plenty more on the way. | 23 |
| 5 | continuation | Stick with me. | 14 |
| 6 | continuation | Don't touch that dial. | 22 |
| 7 | continuation | Okay, onward. | 13 |
| 8 | continuation | More coming your way. | 21 |
| 9 | atmosphere.earlyMorning | Early start. Let's get moving. | 30 |
| 10 | atmosphere.earlyMorning | Up and at it. | 13 |
| 11 | atmosphere.earlyMorning | Fresh start out there. | 22 |
| 12 | atmosphere.earlyMorning | Early crew, this one's for you. | 31 |
| 13 | atmosphere.morning | Morning's in motion. | 20 |
| 14 | atmosphere.morning | Good morning energy. | 20 |
| 15 | atmosphere.morning | Let's get this morning going. | 29 |
| 16 | atmosphere.morning | Morning's picking up. | 21 |
| 17 | atmosphere.afternoon | Afternoon's rolling. | 20 |
| 18 | atmosphere.afternoon | Afternoon pick-me-up. | 21 |
| 19 | atmosphere.afternoon | Let's keep the afternoon up. | 28 |
| 20 | atmosphere.afternoon | Afternoon run, here we go. | 26 |
| 21 | atmosphere.evening | Evening's on. | 13 |
| 22 | atmosphere.evening | Evening, and we're still rolling. | 33 |
| 23 | atmosphere.evening | Into the evening we go. | 23 |
| 24 | atmosphere.evening | Evening lift, right here. | 25 |
| 25 | atmosphere.lateNight | Late, but we're still going. | 28 |
| 26 | atmosphere.lateNight | Night crew, keep it up. | 23 |
| 27 | atmosphere.lateNight | Late one, still moving. | 23 |
| 28 | atmosphere.lateNight | Night owls, stay with it. | 25 |
| 29 | greeting.earlyMorning | Morning, early crew. | 20 |
| 30 | greeting.earlyMorning | Up early? Let's do this. | 24 |
| 31 | greeting.earlyMorning | Early start — let's get rolling. | 32 |
| 32 | greeting.morning | Good morning, let's go. | 23 |
| 33 | greeting.morning | Hey, morning. Let's get into it. | 32 |
| 34 | greeting.morning | Morning, everybody. | 19 |
| 35 | greeting.afternoon | Hey there, afternoon crew. | 26 |
| 36 | greeting.afternoon | Good afternoon — let's pick it up. | 34 |
| 37 | greeting.afternoon | Afternoon, everybody. | 21 |
| 38 | greeting.evening | Evening, all. | 13 |
| 39 | greeting.evening | Hey, good evening. Let's roll. | 30 |
| 40 | greeting.evening | Evening — glad you're in. | 25 |
| 41 | greeting.lateNight | Hey, late crew. | 15 |
| 42 | greeting.lateNight | Night owls, let's go. | 21 |
| 43 | greeting.lateNight | Still up? Let's keep it going. | 30 |
| 44 | opener.setup.earlyMorning | Early start, so let's wake things up a little. | 46 |
| 45 | opener.setup.earlyMorning | Rise and shine. We've got songs to get you moving. | 50 |
| 46 | opener.setup.earlyMorning | Let's kick the day off right, one track at a time. | 50 |
| 47 | opener.setup.morning | Let's give this morning a soundtrack. | 37 |
| 48 | opener.setup.morning | We're starting strong and keeping the music coming. | 51 |
| 49 | opener.setup.morning | Let's get this morning moving. Plenty of music on deck. | 55 |
| 50 | opener.setup.afternoon | Afternoon slump? Not here. Let's keep it moving. | 48 |
| 51 | opener.setup.afternoon | Let's lift the afternoon with a run of songs. | 45 |
| 52 | opener.setup.afternoon | Let's power through the afternoon together. | 43 |
| 53 | opener.setup.evening | Evening's here, and the music's just getting going. | 51 |
| 54 | opener.setup.evening | Let's light up the evening with a good run. | 43 |
| 55 | opener.setup.evening | Long day? Let's turn it around with some music. | 47 |
| 56 | opener.setup.lateNight | Night's still young here. Let's keep the energy up. | 51 |
| 57 | opener.setup.lateNight | Still going strong. Let's ride the night out. | 45 |
| 58 | opener.setup.lateNight | We're up late together. Let's keep it rolling. | 46 |

### laidBack (58 lines, 1,616 characters)

| # | Pool | Text | Chars |
|---:|---|---|---:|
| 1 | continuation | No hurry. More soon. | 20 |
| 2 | continuation | Stay as long as you like. | 25 |
| 3 | continuation | We'll keep it easy. | 19 |
| 4 | continuation | Plenty more, no rush. | 21 |
| 5 | continuation | Just sit back. We've got you. | 29 |
| 6 | continuation | Kick back. There's more. | 24 |
| 7 | continuation | Right here with you. | 20 |
| 8 | continuation | We're not going anywhere. | 25 |
| 9 | atmosphere.earlyMorning | Soft start this morning. | 24 |
| 10 | atmosphere.earlyMorning | Early and easy. | 15 |
| 11 | atmosphere.earlyMorning | Slow start, nothing to chase. | 29 |
| 12 | atmosphere.earlyMorning | Early hours. Breathe easy. | 26 |
| 13 | atmosphere.morning | It's a gentle morning. | 22 |
| 14 | atmosphere.morning | Morning, at your own pace. | 26 |
| 15 | atmosphere.morning | No hurry this morning. | 22 |
| 16 | atmosphere.morning | Easy morning stretch. | 21 |
| 17 | atmosphere.afternoon | Slow afternoon. | 15 |
| 18 | atmosphere.afternoon | Afternoon, taking it easy. | 26 |
| 19 | atmosphere.afternoon | Let the afternoon drift. | 24 |
| 20 | atmosphere.afternoon | Lazy afternoon stretch. | 23 |
| 21 | atmosphere.evening | Soft evening. | 13 |
| 22 | atmosphere.evening | Evening. Feet up. | 17 |
| 23 | atmosphere.evening | It's an easy evening. | 21 |
| 24 | atmosphere.evening | Let the evening unwind. | 23 |
| 25 | atmosphere.lateNight | Quiet hours now. | 16 |
| 26 | atmosphere.lateNight | Late and low. | 13 |
| 27 | atmosphere.lateNight | Night's slow and easy. | 22 |
| 28 | atmosphere.lateNight | Just us and the late hours. | 27 |
| 29 | greeting.earlyMorning | Morning. Take it slow. | 22 |
| 30 | greeting.earlyMorning | Early one, huh? Easy now. | 25 |
| 31 | greeting.earlyMorning | Hey there. Quiet start. | 23 |
| 32 | greeting.morning | Morning. No rush. | 17 |
| 33 | greeting.morning | Hi there, good morning. | 23 |
| 34 | greeting.morning | Morning. Make yourself comfy. | 29 |
| 35 | greeting.afternoon | Hey, afternoon. Kick back. | 26 |
| 36 | greeting.afternoon | Afternoon, friend. | 18 |
| 37 | greeting.afternoon | Hi there. Easy afternoon. | 25 |
| 38 | greeting.evening | Evening, friend. | 16 |
| 39 | greeting.evening | Hey there, good evening. | 24 |
| 40 | greeting.evening | Evening. Get comfy. | 19 |
| 41 | greeting.lateNight | Hey, still awake? | 17 |
| 42 | greeting.lateNight | Late one. Hi there. | 19 |
| 43 | greeting.lateNight | Night owl? Get cozy. | 20 |
| 44 | opener.setup.earlyMorning | Nice and slow this morning. We'll wake up together. | 51 |
| 45 | opener.setup.earlyMorning | Let the day start gently. The music's here. | 43 |
| 46 | opener.setup.earlyMorning | Early hours are for taking it easy. Stay a while. | 49 |
| 47 | opener.setup.morning | Slow morning, no pressure. Let the songs keep you company. | 58 |
| 48 | opener.setup.morning | Pour something warm and let the music roll. | 43 |
| 49 | opener.setup.morning | No plans needed. We'll keep the tunes gentle. | 45 |
| 50 | opener.setup.afternoon | Let the afternoon slow down a little. We've got the music. | 58 |
| 51 | opener.setup.afternoon | Feet up if you can. We'll keep it mellow. | 41 |
| 52 | opener.setup.afternoon | No hurry today. Just let it play. | 33 |
| 53 | opener.setup.evening | Let the day go. The evening's for slowing down. | 47 |
| 54 | opener.setup.evening | Dim the lights if you like. We'll keep it soft. | 47 |
| 55 | opener.setup.evening | The evening's yours. Nothing to do but listen. | 46 |
| 56 | opener.setup.lateNight | Late and quiet. We'll keep it soft and low. | 43 |
| 57 | opener.setup.lateNight | The night's gone still. Let's keep it that way. | 47 |
| 58 | opener.setup.lateNight | Just a few of us up now. Get cozy. | 34 |

### minimal (58 lines, 899 characters)

| # | Pool | Text | Chars |
|---:|---|---|---:|
| 1 | continuation | More soon. | 10 |
| 2 | continuation | There's more. | 13 |
| 3 | continuation | Don't go far. | 13 |
| 4 | continuation | Back to it. | 11 |
| 5 | continuation | On we go. | 9 |
| 6 | continuation | Still going. | 12 |
| 7 | continuation | We'll keep going. | 17 |
| 8 | continuation | More music next. | 16 |
| 9 | atmosphere.earlyMorning | Early. | 6 |
| 10 | atmosphere.earlyMorning | Early start. | 12 |
| 11 | atmosphere.earlyMorning | Quiet, early. | 13 |
| 12 | atmosphere.earlyMorning | Early hours. | 12 |
| 13 | atmosphere.morning | Morning. | 8 |
| 14 | atmosphere.morning | Morning, steady. | 16 |
| 15 | atmosphere.morning | Morning set. | 12 |
| 16 | atmosphere.morning | Morning's going. | 16 |
| 17 | atmosphere.afternoon | Afternoon. | 10 |
| 18 | atmosphere.afternoon | Afternoon set. | 14 |
| 19 | atmosphere.afternoon | Steady afternoon. | 17 |
| 20 | atmosphere.afternoon | Afternoon's going. | 18 |
| 21 | atmosphere.evening | Evening. | 8 |
| 22 | atmosphere.evening | Evening set. | 12 |
| 23 | atmosphere.evening | Quiet evening. | 14 |
| 24 | atmosphere.evening | Evening's in. | 13 |
| 25 | atmosphere.lateNight | Late. | 5 |
| 26 | atmosphere.lateNight | Late hours. | 11 |
| 27 | atmosphere.lateNight | Late and quiet. | 15 |
| 28 | atmosphere.lateNight | Night's in. | 11 |
| 29 | greeting.earlyMorning | Morning, early. | 15 |
| 30 | greeting.earlyMorning | Hi. Early one. | 14 |
| 31 | greeting.earlyMorning | It's early. Hi. | 15 |
| 32 | greeting.morning | Morning, all. | 13 |
| 33 | greeting.morning | Hi there. Morning. | 18 |
| 34 | greeting.morning | Hey. Morning. | 13 |
| 35 | greeting.afternoon | Afternoon, all. | 15 |
| 36 | greeting.afternoon | Hi there. Afternoon. | 20 |
| 37 | greeting.afternoon | Hey. Afternoon. | 15 |
| 38 | greeting.evening | Evening, all. | 13 |
| 39 | greeting.evening | Hi there. Evening. | 18 |
| 40 | greeting.evening | Hey. Evening. | 13 |
| 41 | greeting.lateNight | Hi. Late one. | 13 |
| 42 | greeting.lateNight | Hey there. Late hours. | 22 |
| 43 | greeting.lateNight | You're up late. Hi. | 19 |
| 44 | opener.setup.earlyMorning | Early. Music's on. | 18 |
| 45 | opener.setup.earlyMorning | Quiet start. Less talk. | 23 |
| 46 | opener.setup.earlyMorning | Early hours. Easy music. | 24 |
| 47 | opener.setup.morning | Morning. Music's on. | 20 |
| 48 | opener.setup.morning | Steady music from here. | 23 |
| 49 | opener.setup.morning | Less talk, more music. | 22 |
| 50 | opener.setup.afternoon | Afternoon. Music's on. | 22 |
| 51 | opener.setup.afternoon | Easy afternoon music. | 21 |
| 52 | opener.setup.afternoon | Music first. Less talk. | 23 |
| 53 | opener.setup.evening | Evening. Music's on. | 20 |
| 54 | opener.setup.evening | Quiet evening music. | 20 |
| 55 | opener.setup.evening | Music first. Talk later. | 24 |
| 56 | opener.setup.lateNight | Late. Music's on. | 17 |
| 57 | opener.setup.lateNight | Low and easy, late. | 19 |
| 58 | opener.setup.lateNight | Night music. Less talk. | 23 |

-Echo
