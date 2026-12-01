import LightpathKit
#if PRIVATE_SEARCH
import LightpathAI
#endif

@main
struct LessFinderApplication {
    @MainActor static func main() {
        #if PRIVATE_SEARCH
        SearchFeatures.current = AISearchFeature()
        #endif
        LightpathApplication.main()
    }
}
