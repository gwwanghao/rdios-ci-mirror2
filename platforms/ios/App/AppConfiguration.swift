import Foundation
import MotoNavigationCore

enum AppConfiguration {
    /// Direct AMap Web service key. The bundled value makes the app usable on
    /// first launch; riders can replace it in settings.
    static var amapAPIKey: String? {
        AmapKeyConfiguration.resolvedKey(
            bundledKey: Bundle.main.object(forInfoDictionaryKey: "MOTOGPSAmapKey") as? String
        )
    }

    /// Optional self-hosted map tile gateway. Navigation does not require it;
    /// only online surrounding-map tiles and city map downloads use it.
    static var gatewayBaseURL: URL {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--moto-reset-gateway") {
            UserDefaults.standard.removeObject(forKey: GatewayConfiguration.defaultsKey)
        }
        #endif
        return GatewayConfiguration.resolvedURL(
            bundledAddress: Bundle.main.object(forInfoDictionaryKey: "MOTOGPSGatewayBaseURL") as? String
        ) ?? URL(string: "https://example.invalid/moto-gps/api/")!
    }
}
