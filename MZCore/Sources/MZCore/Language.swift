import Foundation

/// What the app says, from its string catalog, in the language the system picked for it.
public func t(_ key: String.LocalizationValue) -> String { String(localized: key) }
