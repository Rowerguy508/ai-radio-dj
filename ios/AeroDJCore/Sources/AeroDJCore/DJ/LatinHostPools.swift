import Foundation

// HELD for the owner's copy OK (-Echo). Spanish and Spanglish back-announce and station-ID
// pools for the Latin host (#196). Every line here is unreviewed copy: naturalness and
// pronunciation are UNVERIFIED (nobody has listened) and on-device behavior is NOT TESTED.
//
// Dark twice over:
// 1. `EditorialTone.hosted(by:genre:)` only reaches this file for a host that speaks Spanish,
//    and `spanishVoiceStyles` is empty today, so every host resolves to English.
// 2. Even with Spanish voices installed, `spanishBreakPoolsApproved` stays `false` until the
//    owner approves these lines. Flipping it is the whole change; the lines themselves do not move.
//
// Same rules as `closing`: whole lines are language segments, `LatinHostScriptRules.problems`
// decides which lines a host may use, station names are slots and never translated, and no line
// states a fact the slots don't carry (no genre, year, instrument, verdict or origin).

public extension LatinHostCopy {
    /// The owner's copy OK for the back-announce and station-ID pools below. Not given: `false`.
    static let spanishBreakPoolsApproved = false

    /// Back-announce templates (HELD for the owner's copy OK). `{title}`/`{artist}` name the song that just played.
    static let backAnnounce: [LatinHostLine] = [
        // Spanish only.
        .init([.es("Esa fue {title}, de {artist}.")]),
        .init([.es("Ahí estuvo {artist}. Era {title}.")]),
        .init([.es("Eso fue {artist}, con {title}.")]),
        .init([.es("Escucharon a {artist}. {title}.")]),
        .init([.es("Ahí lo tienen, {title}, de {artist}.")]),
        .init([.es("Esa canción era {title}, de {artist}.")]),
        .init([.es("Eso que escucharon es {artist}. {title}.")]),
        .init([.es("Muy bien, {title}. {artist}.")]),
        .init([.es("Acabamos de escuchar a {artist}. {title}.")]),
        .init([.es("{title}. Por cierto, es {artist}.")]),
        // Spanglish, Spanish base (light or conversational).
        .init([.es("Esa fue {title}, de {artist}."), .en("There you go.")]),
        .init([.es("Ahí estuvo {artist}."), .en("That was {title}.")]),
        .init([.en("So,"), .es("eso fue {artist}, con {title}.")]),
        .init([.es("{artist}, con {title}."), .en("Just like that.")]),
        .init([.en("By the way,"), .es("esa era {title}, de {artist}.")]),
        .init([.en("Okay,"), .es("esa canción era {title}, de {artist}.")]),
        .init([.es("Acabamos de escuchar a {artist}, con {title}."), .en("Just now.")]),
        .init([.en("All right,"), .es("{title}. Ese era {artist}.")]),
        .init([.es("Eso que escucharon fue {title}, de {artist}."), .en("Right there.")]),
        .init([.en("There it was,"), .es("{title}, de {artist}.")]),
        // Spanglish, Spanish base (conversational only).
        .init([.es("Ahí estuvo {artist},"), .en("that was {title},"), .es("y seguimos.")]),
        .init([.en("All right,"), .es("eso fue {title}, de {artist},"), .en("you know.")]),
        // Spanglish, English base (light or conversational).
        .init([.en("That was {title} from {artist},"), .es("bueno.")]),
        .init([.es("Oye,"), .en("that's {artist}. {title}.")]),
        .init([.es("Ahí está"), .en("{artist}, with {title}.")]),
        .init([.en("{artist}. {title}."), .es("Listo.")]),
        .init([.es("Entonces,"), .en("there you go, {title} from {artist}.")]),
        .init([.en("That one was {title}, by {artist}."), .es("Dale.")]),
        .init([.es("Mira,"), .en("that's {artist} you just heard. {title}.")]),
        .init([.es("Pues,"), .en("okay, that's {title}. {artist}.")]),
        .init([.en("Just had {artist} on. {title}."), .es("Ahí mismo.")]),
        .init([.es("Por cierto,"), .en("that was {title}. {artist}.")]),
        // Spanglish, English base (conversational only).
        .init([.es("Oye,"), .en("that was {title} from {artist},"), .es("ahí mismo.")]),
        .init([.en("That's {artist},"), .es("con {title},"), .en("right there.")]),
    ]

    /// Station-ID templates (HELD for the owner's copy OK). `{station}` is the station's own name, never translated.
    static let stationID: [LatinHostLine] = [
        // Spanish only.
        .init([.es("{station}. Quédense un rato.")]),
        .init([.es("Están en {station}.")]),
        .init([.es("Seguimos por aquí, en {station}.")]),
        .init([.es("Tienen {station} sintonizado.")]),
        .init([.es("{station}. Qué bueno tenerlos.")]),
        .init([.es("Esto es {station}, por si acaso.")]),
        .init([.es("{station} los acompaña.")]),
        .init([.es("Aquí mismo, en {station}.")]),
        // Spanglish, Spanish base (light or conversational).
        .init([.es("{station}. Quédense un rato."), .en("No rush.")]),
        .init([.es("Están en {station}."), .en("Stay with us.")]),
        .init([.es("Seguimos por aquí, en {station}."), .en("Right here.")]),
        .init([.en("Okay,"), .es("tienen {station} sintonizado.")]),
        .init([.en("Hey,"), .es("{station}. Qué bueno tenerlos.")]),
        .init([.en("By the way,"), .es("esto es {station}.")]),
        .init([.en("So,"), .es("{station} los acompaña.")]),
        .init([.es("Aquí mismo, en {station}."), .en("Stay tuned.")]),
        // Spanglish, Spanish base (conversational only).
        .init([.es("Están en {station},"), .en("stay with us,"), .es("un rato más.")]),
        .init([.en("Okay,"), .es("seguimos aquí en {station},"), .en("no rush.")]),
        // Spanglish, English base (light or conversational).
        .init([.en("{station}. Stick around a while."), .es("Aquí estamos.")]),
        .init([.es("Oye,"), .en("you're on {station}.")]),
        .init([.en("Still hanging out on {station},"), .es("pues.")]),
        .init([.es("Bueno,"), .en("you've got {station} on.")]),
        .init([.en("{station}. Good to have you,"), .es("de verdad.")]),
        .init([.en("It's {station}, just so you know,"), .es("ya saben.")]),
        .init([.en("{station}'s got you covered."), .es("Tranquilos.")]),
        .init([.es("Mira,"), .en("right here on {station}.")]),
        // Spanglish, English base (conversational only).
        .init([.en("You're on {station},"), .es("con calma,"), .en("no rush.")]),
        .init([.es("Oye,"), .en("still hanging out on {station},"), .es("dale.")]),
    ]

    /// Back-announce lines that pass every rule for this host and genre, in bank order.
    /// Empty for an English host.
    static func backAnnouncePool(host: ResolvedHostLanguage, genre: LatinGenre?) -> [LatinHostLine] {
        pool(backAnnounce, host: host, genre: genre)
    }

    /// Station-ID lines that pass every rule for this host and genre, in bank order.
    /// Empty for an English host.
    static func stationIDPool(host: ResolvedHostLanguage, genre: LatinGenre?) -> [LatinHostLine] {
        pool(stationID, host: host, genre: genre)
    }

    private static func pool(_ bank: [LatinHostLine], host: ResolvedHostLanguage, genre: LatinGenre?) -> [LatinHostLine] {
        bank.filter { line in
            if let g = line.genres, !(genre.map(g.contains) ?? false) { return false }
            return LatinHostScriptRules.problems(line, host: host, genre: genre).isEmpty
        }
    }
}
