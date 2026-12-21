import Foundation

// #200 (-Echo): the one switch for on-device weather interludes.
//
// Used by the DJ house-style copy (`WeatherHouseStyle`, #739) and by the briefing weather caller
// (`FactExtraLineSource.briefingLines`, #740). Both PRs carry this file byte for byte, so each
// compiles alone and git merges the identical addition cleanly.
//
// Off: ordinary breaks keep the plain #401 weather lines and briefings carry no weather.
// On: house-style lines in ordinary breaks, and a weather line in briefing breaks that air
// personal updates. Turning it on needs the owner's OK of the spoken copy first.
public enum WeatherInterludes {
    public static let isEnabled = false
}
