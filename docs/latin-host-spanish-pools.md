# Latin host: Spanish and Spanglish back-announce and station-ID pools (copy proposal)

**Status: HELD for the owner's copy OK. Draft copy, nothing is spoken.** Naturalness, pronunciation and dialect are **UNVERIFIED** (nobody has listened to any line). On-device behavior is **NOT TESTED**. Paid voice stays off; nothing is rendered or spent.

Written Dec 5, 2026 (ET) by Echo against `origin/integration/device-duo` @ `b1be64a2`. Tightened the same day after Orion's review of the first-draft weak lines (still HELD, still draft, flag still false). #680 is merged into integration, so this is based on integration, not on #680's branch. Code and tests: PR #754 from `echo/latin-host-spanish-pools` (draft, HELD).

## What this proposes

The Latin host today swaps only the **closing** pool (`LatinHostCopy.closing`). Back-announces and station IDs stay English. This adds a Spanish/Spanglish bank for each, in the same line format (`LatinHostLine` language segments), filtered by the same rules (`LatinHostScriptRules.problems`: Spanglish switch and word bounds, no hype, no stereotype phrases, no identity claims, 12 words at most, no `¡`/`!` off the dance genres; these lines use none). Language switches are at a clause or sentence boundary, not mid-clause.

| Pool | English pool (warm) | Spanish-only | Spanglish, Spanish base | Spanglish, English base |
|---|---|---|---|---|
| Back-announce | 10 | 10 | 10 light + 2 conversational-only | 10 light + 2 conversational-only |
| Station ID | 8 | 8 | 8 light + 2 conversational-only | 8 light + 2 conversational-only |

Total: **34 back-announce lines and 28 station-ID lines** (62). Pool depth per host mode (measured with the real filter, any genre, since no line is genre-tagged):

| Host mode | Back-announce | Station ID |
|---|---|---|
| Spanish, no Spanglish | 10 | 8 |
| Spanish, Spanglish light | 10 | 8 |
| Spanish, Spanglish conversational | 12 | 10 |
| English, Spanglish light | 13 | 10 |
| English, Spanglish conversational | 15 | 12 |

Every mode has at least the English depth (10 / 8). The English-base pools are deeper because 3 back-announce lines and 2 station-ID lines are balanced (as many English words as Spanish) and Fry's rule lets either base use them: "Ahí estuvo {artist}. That was {title}.", "{artist}, con {title}. Just like that.", "There it was. {title}, de {artist}.", "Están en {station}. Stay with us.", "By the way, esto es {station}." Light hosts never see the two-switch lines.

## Tighten pass (Dec 5, 2026, America/New_York)

Orion asked that the first-draft weak lines be rewritten or replaced, not dropped in a way that shrinks the pools, and that language switches sit at clause or sentence boundaries. 12 back-announce lines and 10 station-ID lines changed. Depth per host mode is unchanged. `spanishBreakPoolsApproved` is still `false`. Fry's every-Spanglish-line-switches rule and voice-style gating were not changed.

| Pool | Before | After | Why |
|---|---|---|---|
| Back-announce | Escucharon a {artist}. {title}. | Eso era {title}, de {artist}. | Announcer-ish; replaced, same English source #4 |
| Back-announce | Acabamos de escuchar a {artist}. {title}. | Esa era de {artist}. {title}. | Announcer-ish; replaced, same English source #9 |
| Back-announce | Acabamos de escuchar a {artist}, con {title}. Just now. | Ahí quedó {title}, de {artist}. Just now. | Announcer-ish Spanish half; English tail kept |
| Back-announce | Ahí está {artist}, with {title}. | That was {artist}. Era {title}. | Clause-internal mix; now a sentence boundary |
| Back-announce | Entonces, there you go, {title} from {artist}. | There you go, {title} from {artist}. Así fue. | Phrase-book opener dropped |
| Back-announce | Mira, that's {artist} you just heard. {title}. | That's {artist} you just heard. {title}. Así. | Phrase-book opener dropped |
| Back-announce | There it was, {title}, de {artist}. | There it was. {title}, de {artist}. | Mid-clause punctuation; same words |
| Back-announce | Ahí estuvo {artist}, that was {title}, y seguimos. | Ahí estuvo {artist}. That was {title}. Y seguimos. | Mid-clause punctuation; same words |
| Back-announce | All right, eso fue {title}, de {artist}, you know. | All right, eso fue {title}, de {artist}. Yeah. | “you know” was in the same family as “ya saben.” |
| Back-announce | That was {title} from {artist}, bueno. | That was {title} from {artist}. Bueno. | Mid-clause punctuation; same words |
| Back-announce | Oye, that was {title} from {artist}, ahí mismo. | Oye, that was {title} from {artist}. Ahí mismo. | Mid-clause punctuation; same words |
| Back-announce | That's {artist}, con {title}, right there. | That's {artist}. Con {title}. Right there. | Mid-clause mix; now three short clauses |
| Station ID | {station}. Qué bueno tenerlos. | {station}. Aquí nos quedamos. | Compliment dropped |
| Station ID | Hey, {station}. Qué bueno tenerlos. | Hey, {station}. Seguimos aquí. | Compliment dropped |
| Station ID | Mira, right here on {station}. | Right here on {station}. Con ustedes. | Phrase-book opener dropped |
| Station ID | It's {station}, just so you know, ya saben. | It's {station}, just so you know. Así. | Phrase-book closer dropped |
| Station ID | Están en {station}, stay with us, un rato más. | Están en {station}. Stay with us. Un rato más. | Mid-clause punctuation; same words |
| Station ID | Okay, seguimos aquí en {station}, no rush. | Okay, seguimos aquí en {station}. No rush. | Mid-clause punctuation; same words |
| Station ID | Still hanging out on {station}, pues. | Still hanging out on {station}. Seguimos. | Mid-clause tag; “Pues.” alone was weak, so the closer is now “Seguimos.” |
| Station ID | {station}. Good to have you, de verdad. | {station}. Good to have you. De verdad. | Mid-clause punctuation; the English compliment is the source line, still listed as weak |
| Station ID | You're on {station}, con calma, no rush. | You're on {station}. Con calma. No rush. | Mid-clause punctuation; same words |
| Station ID | Oye, still hanging out on {station}, dale. | Oye, still hanging out on {station}. Dale. | Mid-clause punctuation; same words |

## Rules these lines follow

- **Slots only.** Back-announce lines use exactly `{title}` and `{artist}` (the song that just played). Station-ID lines use exactly one `{station}`. No line states a genre, year, instrument, tempo, origin or verdict, and none mentions weather, time or news.
- **Station names verbatim.** `{station}` is the listener's or built-in name, never translated and never wrapped in an article (no "la {station}"), so a name of any gender or language works. Tests fill names with accents, digits and `&` and require them back unchanged.
- **Register.** "ustedes" plural, matching Fry's closings ("Seguimos aquí con ustedes"). Neutral Latin-American Spanish that a Caribbean voice can also say. **No Dominican-only slang**: the host's own prompt rules say not to invent slang or assume everyone speaks alike, and no one can check slang by ear yet. The pool is not gated by voice style (the closings are not either); that is an open owner/Fry question, not a change in this PR.
- **No announcer boilerplate, no assistant phrasing, no hype** ("temazo", "increíble", "el mejor" and the rest of `forbiddenSpanishHype` are checked by the real validator in tests).
- **Spanglish is short and structural**: the base language always has at least as many words as the other, one switch (light) or two (conversational), at most 4 (light) or 8 (conversational) words in the other language. Switches happen at a clause or sentence boundary, not mid-clause. Short discourse markers at the start of a line ("Okay,", "So,", "Oye,", "By the way,") are treated as their own clause.

## Estimated durations

Estimate = words after slot fill ÷ 2.5 words per second (the repo's 150 wpm estimator, `SpokenDurationEstimate`), rounded up; the last column adds a **1.2 allowance for Spanish syllables per word, which is my assumption, not a measurement**. Slots filled with a 3-word title, a 2-word artist and a 2-word station name ("Morning Calm"). Longest line: **12 words, 5 s (repo), 5.8 s with allowance** (back-announce); station IDs at most 10 words, 4 s, 4.8 s. A test also fills a 6-word title, 3-word artist and 3-word station and requires every line to stay under 12 s alone. The 12 s cap applies to the whole break, and the planner still drops optional lines first to fit it. **No audio was generated, so these are estimates only.**

## The lines

Group key: `es` = Spanish only; `esg` = Spanglish, Spanish base (light or conversational); `esc` = Spanglish, Spanish base, conversational only (two switches); `eng` / `enc` = the same with English base.

### Back-announce

| # | Group | Line | English source | Slots | Words | Est s (repo) | Est s (×1.2 ES) |
|---|---|---|---|---|---|---|---|
| 1 | es | Esa fue {title}, de {artist}. | #1 “So that's {title} from {artist}.” | {artist} {title} | 8 | 4 | 3.8 |
| 2 | es | Ahí estuvo {artist}. Era {title}. | #2 “{artist} there. That's {title}.” | {artist} {title} | 8 | 4 | 3.8 |
| 3 | es | Eso fue {artist}, con {title}. | #3 “That's {artist}, with {title}.” | {artist} {title} | 8 | 4 | 3.8 |
| 4 | es | Eso era {title}, de {artist}. | #4 “{artist}. {title}.” | {artist} {title} | 8 | 4 | 3.8 |
| 5 | es | Ahí lo tienen, {title}, de {artist}. | #5 “There you go, {title} from {artist}.” | {artist} {title} | 9 | 4 | 4.3 |
| 6 | es | Esa canción era {title}, de {artist}. | #6 “That one's {title}, by {artist}.” | {artist} {title} | 9 | 4 | 4.3 |
| 7 | es | Eso que escucharon es {artist}. {title}. | #7 “That's {artist} you just heard. {title}.” | {artist} {title} | 9 | 4 | 4.3 |
| 8 | es | Muy bien, {title}. {artist}. | #8 “Okay, that's {title}. {artist}.” | {artist} {title} | 7 | 3 | 3.4 |
| 9 | es | Esa era de {artist}. {title}. | #9 “Just had {artist} on. {title}.” | {artist} {title} | 8 | 4 | 3.8 |
| 10 | es | {title}. Por cierto, es {artist}. | #10 “{title}. That's {artist}, by the way.” | {artist} {title} | 8 | 4 | 3.8 |
| 11 | esg | Esa fue {title}, de {artist}. There you go. | #1 “So that's {title} from {artist}.” | {artist} {title} | 11 | 5 | 5.3 |
| 12 | esg | Ahí estuvo {artist}. That was {title}. | #2 “{artist} there. That's {title}.” | {artist} {title} | 9 | 4 | 4.3 |
| 13 | esg | So, eso fue {artist}, con {title}. | #3 “That's {artist}, with {title}.” | {artist} {title} | 9 | 4 | 4.3 |
| 14 | esg | {artist}, con {title}. Just like that. | #4 “{artist}. {title}.” | {artist} {title} | 9 | 4 | 4.3 |
| 15 | esg | By the way, esa era {title}, de {artist}. | #5 “There you go, {title} from {artist}.” | {artist} {title} | 11 | 5 | 5.3 |
| 16 | esg | Okay, esa canción era {title}, de {artist}. | #6 “That one's {title}, by {artist}.” | {artist} {title} | 10 | 4 | 4.8 |
| 17 | esg | Ahí quedó {title}, de {artist}. Just now. | #7 “That's {artist} you just heard. {title}.” | {artist} {title} | 10 | 4 | 4.8 |
| 18 | esg | All right, {title}. Ese era {artist}. | #8 “Okay, that's {title}. {artist}.” | {artist} {title} | 9 | 4 | 4.3 |
| 19 | esg | Eso que escucharon fue {title}, de {artist}. Right there. | #9 “Just had {artist} on. {title}.” | {artist} {title} | 12 | 5 | 5.8 |
| 20 | esg | There it was. {title}, de {artist}. | #10 “{title}. That's {artist}, by the way.” | {artist} {title} | 9 | 4 | 4.3 |
| 21 | esc | Ahí estuvo {artist}. That was {title}. Y seguimos. | extra (no direct source) | {artist} {title} | 11 | 5 | 5.3 |
| 22 | esc | All right, eso fue {title}, de {artist}. Yeah. | extra (no direct source) | {artist} {title} | 11 | 5 | 5.3 |
| 23 | eng | That was {title} from {artist}. Bueno. | #1 “So that's {title} from {artist}.” | {artist} {title} | 9 | 4 | 4.3 |
| 24 | eng | Oye, that's {artist}. {title}. | #2 “{artist} there. That's {title}.” | {artist} {title} | 7 | 3 | 3.4 |
| 25 | eng | That was {artist}. Era {title}. | #3 “That's {artist}, with {title}.” | {artist} {title} | 8 | 4 | 3.8 |
| 26 | eng | {artist}. {title}. Listo. | #4 “{artist}. {title}.” | {artist} {title} | 6 | 3 | 2.9 |
| 27 | eng | There you go, {title} from {artist}. Así fue. | #5 “There you go, {title} from {artist}.” | {artist} {title} | 11 | 5 | 5.3 |
| 28 | eng | That one was {title}, by {artist}. Dale. | #6 “That one's {title}, by {artist}.” | {artist} {title} | 10 | 4 | 4.8 |
| 29 | eng | That's {artist} you just heard. {title}. Así. | #7 “That's {artist} you just heard. {title}.” | {artist} {title} | 10 | 4 | 4.8 |
| 30 | eng | Pues, okay, that's {title}. {artist}. | #8 “Okay, that's {title}. {artist}.” | {artist} {title} | 8 | 4 | 3.8 |
| 31 | eng | Just had {artist} on. {title}. Ahí mismo. | #9 “Just had {artist} on. {title}.” | {artist} {title} | 10 | 4 | 4.8 |
| 32 | eng | Por cierto, that was {title}. {artist}. | #10 “{title}. That's {artist}, by the way.” | {artist} {title} | 9 | 4 | 4.3 |
| 33 | enc | Oye, that was {title} from {artist}. Ahí mismo. | extra (no direct source) | {artist} {title} | 11 | 5 | 5.3 |
| 34 | enc | That's {artist}. Con {title}. Right there. | extra (no direct source) | {artist} {title} | 9 | 4 | 4.3 |

### Station ID

| # | Group | Line | English source | Slots | Words | Est s (repo) | Est s (×1.2 ES) |
|---|---|---|---|---|---|---|---|
| 1 | es | {station}. Quédense un rato. | #1 “{station}. Stick around a while.” | {station} | 5 | 2 | 2.4 |
| 2 | es | Están en {station}. | #2 “You're on {station}.” | {station} | 4 | 2 | 1.9 |
| 3 | es | Seguimos por aquí, en {station}. | #3 “Still hanging out on {station}.” | {station} | 6 | 3 | 2.9 |
| 4 | es | Tienen {station} sintonizado. | #4 “You've got {station} on.” | {station} | 4 | 2 | 1.9 |
| 5 | es | {station}. Aquí nos quedamos. | #5 “{station}. Good to have you.” | {station} | 5 | 2 | 2.4 |
| 6 | es | Esto es {station}, por si acaso. | #6 “It's {station}, just so you know.” | {station} | 7 | 3 | 3.4 |
| 7 | es | {station} los acompaña. | #7 “{station}'s got you covered.” | {station} | 4 | 2 | 1.9 |
| 8 | es | Aquí mismo, en {station}. | #8 “Right here on {station}.” | {station} | 5 | 2 | 2.4 |
| 9 | esg | {station}. Quédense un rato. No rush. | #1 “{station}. Stick around a while.” | {station} | 7 | 3 | 3.4 |
| 10 | esg | Están en {station}. Stay with us. | #2 “You're on {station}.” | {station} | 7 | 3 | 3.4 |
| 11 | esg | Seguimos por aquí, en {station}. Right here. | #3 “Still hanging out on {station}.” | {station} | 8 | 4 | 3.8 |
| 12 | esg | Okay, tienen {station} sintonizado. | #4 “You've got {station} on.” | {station} | 5 | 2 | 2.4 |
| 13 | esg | Hey, {station}. Seguimos aquí. | #5 “{station}. Good to have you.” | {station} | 5 | 2 | 2.4 |
| 14 | esg | By the way, esto es {station}. | #6 “It's {station}, just so you know.” | {station} | 7 | 3 | 3.4 |
| 15 | esg | So, {station} los acompaña. | #7 “{station}'s got you covered.” | {station} | 5 | 2 | 2.4 |
| 16 | esg | Aquí mismo, en {station}. Stay tuned. | #8 “Right here on {station}.” | {station} | 7 | 3 | 3.4 |
| 17 | esc | Están en {station}. Stay with us. Un rato más. | extra (no direct source) | {station} | 10 | 4 | 4.8 |
| 18 | esc | Okay, seguimos aquí en {station}. No rush. | extra (no direct source) | {station} | 8 | 4 | 3.8 |
| 19 | eng | {station}. Stick around a while. Aquí estamos. | #1 “{station}. Stick around a while.” | {station} | 8 | 4 | 3.8 |
| 20 | eng | Oye, you're on {station}. | #2 “You're on {station}.” | {station} | 5 | 2 | 2.4 |
| 21 | eng | Still hanging out on {station}. Seguimos. | #3 “Still hanging out on {station}.” | {station} | 7 | 3 | 3.4 |
| 22 | eng | Bueno, you've got {station} on. | #4 “You've got {station} on.” | {station} | 6 | 3 | 2.9 |
| 23 | eng | {station}. Good to have you. De verdad. | #5 “{station}. Good to have you.” | {station} | 8 | 4 | 3.8 |
| 24 | eng | It's {station}, just so you know. Así. | #6 “It's {station}, just so you know.” | {station} | 8 | 4 | 3.8 |
| 25 | eng | {station}'s got you covered. Tranquilos. | #7 “{station}'s got you covered.” | {station} | 6 | 3 | 2.9 |
| 26 | eng | Right here on {station}. Con ustedes. | #8 “Right here on {station}.” | {station} | 7 | 3 | 3.4 |
| 27 | enc | You're on {station}. Con calma. No rush. | extra (no direct source) | {station} | 8 | 4 | 3.8 |
| 28 | enc | Oye, still hanging out on {station}. Dale. | extra (no direct source) | {station} | 8 | 4 | 3.8 |

## Remaining weak lines (listen before approving)

1. **Open question for the owner or Fry, first.** Fry's rule requires at least one language switch in every Spanglish line, so a Spanglish host never speaks a plain line. Tags like "Dale.", "Listo.", "Bueno.", "Así.", "Oye," on every break can still sound forced. The fix is a rule change (let base-only lines into the Spanglish pool), not copy. This PR does not change that rule.
2. **Open question for the owner or Fry.** The pool is not gated by voice style, because the closings are not either. A Caribbean-only or Mexican-only tag would be a follow-up if the owner wants one. No Dominican-only slang was added, for the same reason.
3. Generic English tails in the Spanish-base pool ("There you go.", "Just like that.", "Just now.", "Right there.") are still plausible but generic. "Just now." and "Right there." may still sound abrupt.
4. "Eso que escucharon es/fue {artist}…" is still a long way to say "that was." It was not in the named rewrite list, so it stayed; a shorter line already exists in the same pool ("Eso fue {artist}").
5. "Muy bien, {title}." is a mild positive reaction. It is not on the hype list. Drop it if the owner wants no reactions either.
6. "{station}. Good to have you. De verdad." keeps the English source's compliment. Only the Spanish "Qué bueno tenerlos" was dropped. Drop this one too if the owner wants no compliments.
7. "Yeah." as a conversational closer is plain but a bit flat.
8. Titles in a different language than the line. `{title}` and `{artist}` are read by the Spanish voice. An English title inside a Spanish line may be mispronounced. The host prompt rules already ask for correct pronunciation. NOT TESTED.

## What is wired, and the gate

- `LatinHostPools.swift` (new, Core only): the two banks, `backAnnouncePool` / `stationIDPool` (same filter as `closingPool`), and `LatinHostCopy.spanishBreakPoolsApproved = false`.
- `LatinHost.swift`: `EditorialTone.hosted(by:genre:)` gains `spanishBreakPoolsApproved:` (defaulting to the flag). When true and the host speaks Spanish, `backAnnounce` and `stationID` are swapped; `combined`, `artistFocus` and all other pools are unchanged. **`DJBreakSession.swift` is not touched.**
- **Dark twice**: (1) `spanishVoiceStyles` is empty today, so every host resolves to English and `hosted(by:)` returns the personality's own tone, byte for byte; (2) even with Spanish voices installed, the new pools stay unreachable until `spanishBreakPoolsApproved` is flipped to `true` (the one-line change that records the owner's copy OK).
- Not done here: the bundled-clip resolver and pre-render manifest. All of these lines carry slots, so none are whole-line fixed stock lines.

## Tests (`LatinHostPoolsTests`, 14)

Slots, no repeats or sharing with any other pool, depth equals English per host mode and genre, no dead lines, Spanglish bounds, 12 s cap with long names, the flag pinned off, flag off keeps every personality's pools for every host and every station preference (with and without voices), flag on swaps only those two pools, English or no-voice hosts unchanged even with the flag on, slots resolve and station names stay verbatim, and the first-draft weak phrases are gone with language switches at clause or sentence boundaries.

Mutation check (each mutant run against the new tests, then restored; from the first commit):

| Mutant | Result |
|---|---|
| Swap pools regardless of the flag | killed (460 failures) |
| Flag default `true` | killed (661) |
| Drop a slot from a pool line | killed (2) |
| Pool ignores `problems` | killed (306) |
| English host allowed through the guard | equivalent: `closingPool` is empty for an English host, so `hosted(by:)` already returns `self` |

## To go live (owner's decision)

1. **Open question, first:** should Fry's rule that every Spanglish line must switch languages be relaxed, so a Spanglish host can also speak a plain Spanish or English line? That is the main remaining naturalness risk. This PR does not change the rule.
2. **Open question:** should these pools (or the closings) be gated by voice style (Caribbean, Mexican, neutral), or stay style-agnostic as they are today?
3. Owner reads and approves, edits or drops lines, including any remaining weak ones above. Ideally someone listens to a sample on a Spanish device voice first. Naturalness is still **UNVERIFIED**.
4. Flip `spanishBreakPoolsApproved` to `true` in a small PR (no other change), after the Spanish voice inventory (#197) is real.
