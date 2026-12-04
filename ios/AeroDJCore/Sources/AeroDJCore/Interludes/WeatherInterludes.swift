import Foundation

// #200 (-Echo): the one switch for on-device weather interludes.
//
// Off: no briefing break asks for a weather line (`FactExtraLineSource.briefingLines` offers
// nothing), so briefings sound exactly as before. On: a briefing break that airs personal updates
// adds the weather line `FactInterludeComposer.briefingLines` writes, inside the 45 s cap.
// The DJ house-style copy (#739, `WeatherHouseStyle`) is meant to share this switch: once both
// land, `WeatherHouseStyle.isEnabled` becomes `WeatherInterludes.isEnabled` (one line), so one
// flip turns on the copy and its briefing caller together. Spoken copy needs the owner's OK first.
public enum WeatherInterludes {
    public static let isEnabled = false
}
