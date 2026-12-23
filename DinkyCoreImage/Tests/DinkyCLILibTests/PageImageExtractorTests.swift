import DinkyCoreShared
import XCTest

final class PageImageExtractorTests: XCTestCase {

    private let page = URL(string: "https://example.com/work/index.html")!

    private func found(_ html: String) -> [String] {
        PageImageExtractor.imageURLs(inHTML: html, pageURL: page).map(\.absoluteString)
    }

    func testResolvesRelativeAddressesAndDropsRepeats() {
        XCTAssertEqual(found(#"<img src="hero.jpg"><img src='/img/a.png'><img src=//cdn.example.com/b.webp><img src="hero.jpg#x">"#), [
            "https://example.com/work/hero.jpg",
            "https://example.com/img/a.png",
            "https://cdn.example.com/b.webp",
        ])
    }

    func testBaseTagMovesRelativeAddresses() {
        XCTAssertEqual(found(#"<base href="https://cdn.example.com/x/"><img src="a.jpg">"#), ["https://cdn.example.com/x/a.jpg"])
    }

    func testSrcsetCountsOnceAtItsLargest() {
        XCTAssertEqual(found(#"<img src="a-500.jpg" srcset="a-500.jpg 500w, a-3200.jpg 3200w, a-800.jpg 800w">"#),
                       ["https://example.com/work/a-3200.jpg"])
        XCTAssertEqual(found(#"<img src="a.jpg" srcset="a.jpg, a@2x.jpg 2x">"#), ["https://example.com/work/a@2x.jpg"])
    }

    func testSrcsetAddressWithCommas() {
        XCTAssertEqual(found(#"<img srcset="https://c.com/w_400,h_300/a.jpg 400w, https://c.com/w_900,h_600/a.jpg 900w">"#),
                       ["https://c.com/w_900,h_600/a.jpg"])
    }

    func testPictureIsOneImage() {
        XCTAssertEqual(found(#"""
        <picture>
          <source media="(max-width: 600px)" srcset="small.avif">
          <source type="image/avif" srcset="big.avif 1x">
          <img src="big.jpg">
        </picture>
        """#), ["https://example.com/work/big.avif"])
    }

    func testLazyImageUsesRealAddress() {
        XCTAssertEqual(found(#"<img src="data:image/gif;base64,R0lGOD" data-src="real.jpg">"#), ["https://example.com/work/real.jpg"])
        XCTAssertEqual(found(#"<img src="data:image/gif;base64,R0lGOD">"#), [])
    }

    func testVideoPosterPreloadAndEntities() {
        XCTAssertEqual(found(#"""
        <video poster="p.jpg"></video><link rel="preload" as="image" href="/i?u=a&amp;w=9"><link rel="icon" href="f.png">
        """#), ["https://example.com/work/p.jpg", "https://example.com/i?u=a&w=9"])
    }

    func testIgnoresCommentsScriptsAndSVG() {
        XCTAssertEqual(found(#"<!-- <img src="no.jpg"> --><script>var x='<img src="no2.jpg">'</script><img src="logo.svg"><img src="yes.jpg">"#),
                       ["https://example.com/work/yes.jpg"])
    }

    func testInlineStyleBackgrounds() {
        XCTAssertEqual(found(#"<div style="background-image:url(&quot;bg.jpg&quot;)"></div><style>.a{background:url(b.png)} .zz{background:url(c.png)}</style><p class="a">"#),
                       ["https://example.com/work/bg.jpg", "https://example.com/work/b.png"])
    }

    func testStylesheetOnlyCountsRulesThePageUses() {
        let css = #"""
        /* .hero{background:url(old.jpg)} */
        @font-face{font-family:X;src:url(x.woff2)}
        .hero{background-image:url("../img/hero.jpg")}
        .other-page{background-image:url(../img/other.jpg)}
        @media (min-width:900px){.hero .inner,.nope{background:url(../img/wide.jpg)}}
        body{background:url(data:image/png;base64,AAAA)}
        """#
        let urls = PageImageExtractor.imageURLs(
            inCSS: css,
            stylesheetURL: URL(string: "https://cdn.example.com/css/site.css")!,
            usedNames: PageImageExtractor.namesUsed(inHTML: #"<div class="hero big"><p id='inner' class=inner>"#)
        )
        XCTAssertEqual(urls.map(\.absoluteString), ["https://cdn.example.com/img/hero.jpg", "https://cdn.example.com/img/wide.jpg"])
    }

    func testStylesheetLinks() {
        let html = #"<link rel="stylesheet" href="/a.css"><link href=b.css rel='preload stylesheet'><link rel="stylesheet" media="print" href="p.css"><link rel="icon" href="i.png">"#
        XCTAssertEqual(PageImageExtractor.stylesheetURLs(inHTML: html, pageURL: page).map(\.absoluteString),
                       ["https://example.com/a.css", "https://example.com/work/b.css"])
    }

    func testScriptDataOnlyWhenThereIsNothingElse() {
        let script = #"<script>{"image":"https:\/\/cdn.example.com\/a.jpg?x=1"}</script>"#
        XCTAssertEqual(found(script), ["https://cdn.example.com/a.jpg?x=1"])
        XCTAssertEqual(found(script + #"<img src="b.jpg">"#), ["https://example.com/work/b.jpg"])
    }

    func testSuggestedNames() {
        func name(_ s: String) -> String { PageImageExtractor.suggestedName(for: URL(string: s)!) }
        XCTAssertEqual(name("https://x.com/a/My%20Hero.jpg?w=2"), "My Hero")
        XCTAssertEqual(name("https://x.com/_next/image?url=%2Fimg%2Fhero.png&w=3840&q=75"), "hero")
        XCTAssertEqual(name("https://x.com/"), "image")
    }

    func testSizesOfOnePictureShareAKey() {
        func key(_ s: String) -> String { PageImageExtractor.variantKey(for: URL(string: s)!) }
        let hero = key("https://x.com/a/hero.jpg")
        for s in ["hero-500w.jpg", "hero-p-800.jpg", "hero-300x200.jpg", "hero@2x.jpg", "hero.jpg?w=800&q=75"] {
            XCTAssertEqual(key("https://x.com/a/" + s), hero, s)
        }
        for s in ["https://x.com/b/hero.jpg", "https://x.com/a/hero-01.jpg", "https://x.com/a/hero-2024.jpg", "https://x.com/a/hero.jpg?id=2"] {
            XCTAssertNotEqual(key(s), hero, s)
        }
        XCTAssertNotEqual(key("https://x.com/_next/image?url=%2Fa.png&w=64"), key("https://x.com/_next/image?url=%2Fb.png&w=64"))
        XCTAssertEqual(key("https://x.com/_next/image?url=%2Fa.png&w=64"), key("https://x.com/_next/image?url=%2Fa.png&w=828"))
    }

    func testCloudflareSizesShareAKeyButFoldersDoNot() {
        func url(_ width: Int, _ path: String) -> URL {
            URL(string: "https://x.com/cdn-cgi/image/width=\(width),format=auto,quality=80/\(path)")!
        }
        XCTAssertEqual(PageImageExtractor.variantKey(for: url(320, "a/icon.webp")), PageImageExtractor.variantKey(for: url(160, "a/icon.webp")))
        XCTAssertNotEqual(PageImageExtractor.variantKey(for: url(480, "work/throne/gallery-01.webp")),
                          PageImageExtractor.variantKey(for: url(480, "work/scenery/gallery-01.webp")))
        XCTAssertEqual(
            PageImageExtractor.suggestedNames(for: [
                url(480, "work/throne/gallery-01.webp"), url(480, "work/scenery/gallery-01.webp"),
                url(320, "a/icon.webp"), url(160, "a/icon.webp"),
            ]),
            ["throne-gallery-01", "scenery-gallery-01", "icon", "icon"]
        )
    }

    func testLocalAddresses() {
        for s in ["http://localhost:3000/a.png", "http://127.0.0.1/a", "http://192.168.1.1/a", "http://10.0.0.2/a", "http://172.20.0.1/a", "http://nas.local/a", "http://[::1]/a"] {
            XCTAssertTrue(PageImageExtractor.isLocalAddress(URL(string: s)!), s)
        }
        for s in ["https://example.com/a", "https://172.64.0.1/a", "https://8.8.8.8/a", "https://fd-cdn.com/a"] {
            XCTAssertFalse(PageImageExtractor.isLocalAddress(URL(string: s)!), s)
        }
    }
}
