import LightpathKit
#if AI_SEARCH
import LightpathAI
#endif

@main
struct LessFinderApplication {
    @MainActor static func main() {
        #if AI_SEARCH
        SearchFeatures.current = AISearchFeature()
        #endif
        LightpathApplication.main()
    }
}
