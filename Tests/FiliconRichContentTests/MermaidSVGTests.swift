import Foundation
import Testing
import CustomDump
@testable import FiliconRichContent

@Suite("Mermaid output SVG safety")
struct MermaidSVGTests {
    @Test(arguments: [1, 64, 65])
    func architectureGlyphViewportsHaveIndependentBoundsAndANestingBudget(count: Int) throws {
        let glyph = "<svg width=\"80\" height=\"30\" viewBox=\"0 0 80 80\"><g><circle cx=\"40\" cy=\"40\" r=\"20\"/></g></svg>"
        let source = document(String(repeating: glyph, count: count))
        if count > 64 { #expect(MermaidSVG.validated(source) == nil); return }
        let svg = try #require(MermaidSVG.validated(source))
        expectNoDifference(svg.width, 200); expectNoDifference(svg.height, 100)
        expectNoDifference(svg.markup.components(separatedBy: "<svg ").count - 1, count + 1)
        expectNoDifference(MermaidSVG.validated(svg.markup), svg)
    }

    @Test(arguments: [
        "<svg viewBox=\"0 0 80 80\"/>",
        "<svg width=\"80\" height=\"30\"/>",
        "<svg width=\"0\" height=\"30\" viewBox=\"0 0 80 80\"/>",
        "<svg width=\"20001\" height=\"30\" viewBox=\"0 0 80 80\"/>",
        "<svg width=\"80%\" height=\"30\" viewBox=\"0 0 80 80\"/>",
        "<svg width=\"80\" height=\"nan\" viewBox=\"0 0 80 80\"/>",
        "<svg width=\"1e999\" height=\"30\" viewBox=\"0 0 80 80\"/>",
        "<svg width=\"80\" height=\"-30\" viewBox=\"0 0 80 80\"/>",
        "<svg width=\"80\" height=\"30\" viewBox=\"0 0 20001 80\"/>",
        "<svg width=\"80\" height=\"30\" viewBox=\"0 0 80 80\"><use href=\"#node\"/></svg>",
        "<foreignObject><div><svg width=\"80\" height=\"30\" viewBox=\"0 0 80 80\"/></div></foreignObject>"])
    func nestedViewportsCannotBypassDimensionsNamespacesOrResourceChecks(body: String) {
        #expect(MermaidSVG.validated(document(body)) == nil)
    }

    @Test(arguments: ["-webkit-box-orient:vertical", "-webkit-box-orient:horizontal", "text-overflow:ellipsis", "text-overflow:clip", "stroke-miterlimit:10"])
    func architectureAndTreemapLabelStylesStayCanonical(style: String) throws {
        let svg = try #require(MermaidSVG.validated(document("<style>#diagram text{\(style)}</style><text style=\"\(style)\">Delivery</text>")))
        expectNoDifference(MermaidSVG.validated(svg.markup), svg)
    }

    @Test(arguments: ["-webkit-box-orient:vertical horizontal", "-webkit-box-orient:url(#resource)",
        "-webkit-box-orient:var(--mermaid-font-family)", "text-overflow:ellipsis clip", "text-overflow:'custom'",
        "text-overflow:url(https://example.invalid)", "text-overflow:var(--mermaid-font-family)", "stroke-miterlimit:0", "stroke-miterlimit:65", "stroke-miterlimit:1e999"])
    func newLabelStylesRejectUnreviewedValuesAndResources(style: String) {
        #expect(MermaidSVG.validated(document("<text style=\"\(style)\">Delivery</text>")) == nil)
    }

    @Test(arguments: ["default", "preserve"])
    func gitTextSpacingRemainsStaticAndCanonical(space: String) throws {
        let value = try #require(MermaidSVG.validated(document("<text xml:space=\"\(space)\"><tspan xml:space=\"\(space)\">Delivery  branch</tspan></text>")))
        #expect(value.markup.contains("xml:space=\"\(space)\""))
        expectNoDifference(MermaidSVG.validated(value.markup), value)
    }

    @Test(arguments: ["mix-blend-mode:normal", "mix-blend-mode:multiply", "paint-order:normal", "paint-order:stroke", "paint-order:markers fill stroke"])
    func sankeyPaintPropertiesUseOnlyStaticEnums(style: String) throws {
        let value = try #require(MermaidSVG.validated(document("<style>#diagram .flow{\(style)}</style><path class=\"flow\" style=\"\(style)\" d=\"M0 0 L10 10\"/>")))
        expectNoDifference(MermaidSVG.validated(value.markup), value)
    }

    @Test(arguments: [1, 64, 65])
    func onlyPinnedC4IconsFitTheImageBudget(count: Int) throws {
        let source = document(String(repeating: c4Image, count: count))
        if count > 64 { #expect(MermaidSVG.validated(source) == nil); return }
        let value = try #require(MermaidSVG.validated(source))
        expectNoDifference(value.markup.components(separatedBy: "<image ").count - 1, count)
        expectNoDifference(MermaidSVG.validated(value.markup), value)
    }

    @Test(arguments: ["byte", "width", "height", "mime", "two-hrefs", "style", "child", "foreign-url"])
    func modifiedOrResourceBearingC4ImagesAreRejected(mode: String) throws {
        var source = c4Image
        switch mode {
        case "byte":
            var bytes = try #require(Data(base64Encoded: String(c4Icon.dropFirst("data:image/png;base64,".count))))
            bytes[bytes.startIndex + 40] ^= 1
            source = source.replacingOccurrences(of: c4Icon, with: "data:image/png;base64," + bytes.base64EncodedString())
        case "width": source = source.replacingOccurrences(of: "width=\"48\"", with: "width=\"480\"")
        case "height": source = source.replacingOccurrences(of: "height=\"48\"", with: "height=\"49\"")
        case "mime": source = source.replacingOccurrences(of: "data:image/png;", with: "data:image/svg+xml;")
        case "two-hrefs": source = source.replacingOccurrences(of: " xlink:href=", with: " href=\"\(c4Icon)\" xlink:href=")
        case "style": source = source.replacingOccurrences(of: "<image ", with: "<image style=\"width:20000px\" ")
        case "child": source = source.replacingOccurrences(of: "/>", with: "><rect width=\"5\" height=\"5\"/></image>")
        default: source = source.replacingOccurrences(of: c4Icon, with: "https://example.invalid/person.png")
        }
        #expect(MermaidSVG.validated(document(source)) == nil)
    }

    @Test(arguments: [
        "<rect xml:space=\"preserve\"/>", "<text xml:space=\"external\">Delivery</text>",
        "<foreignObject><div xml:space=\"preserve\">Delivery</div></foreignObject>",
        "<text style=\"paint-order:stroke stroke\">Delivery</text>",
        "<text style=\"paint-order:fill stroke markers fill\">Delivery</text>",
        "<text style=\"paint-order:url(#resource)\">Delivery</text>",
        "<text style=\"paint-order:var(--mermaid-font-family)\">Delivery</text>",
        "<text style=\"paint-order:inherit\">Delivery</text>",
        "<text style=\"mix-blend-mode:url(https://example.invalid)\">Delivery</text>",
        "<text style=\"mix-blend-mode:var(--mermaid-font-family)\">Delivery</text>",
        "<text style=\"mix-blend-mode:multiply multiply\">Delivery</text>",
        "<text style=\"mix-blend-mode:screen\">Delivery</text>"])
    func newGrammarPropertiesCannotBroadenTheResourceSubset(body: String) {
        #expect(MermaidSVG.validated(document(body)) == nil)
    }

    private var c4Image: String { "<image xmlns:xlink=\"http://www.w3.org/1999/xlink\" width=\"48\" height=\"48\" xlink:href=\"\(c4Icon)\"/>" }
    // Exact built-in asset from the verified Mermaid 11.16.0 distribution.
    private let c4Icon = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAIAAADYYG7QAAACD0lEQVR4Xu2YoU4EMRCGT+4j8Ai8AhaH4QHgAUjQuFMECUgMIUgwJAgMhgQsAYUiJCiQIBBY+EITsjfTdme6V24v4c8vyGbb+ZjOtN0bNcvjQXmkH83WvYBWto6PLm6v7p7uH1/w2fXD+PBycX1Pv2l3IdDm/vn7x+dXQiAubRzoURa7gRZWd0iGRIiJbOnhnfYBQZNJjNbuyY2eJG8fkDE3bbG4ep6MHUAsgYxmE3nVs6VsBWJSGccsOlFPmLIViMzLOB7pCVO2AtHJMohH7Fh6zqitQK7m0rJvAVYgGcEpe//PLdDz65sM4pF9N7ICcXDKIB5Nv6j7tD0NoSdM2QrU9Gg0ewE1LqBhHR3BBdvj2vapnidjHxD/q6vd7Pvhr31AwcY8eXMTXAKECZZJFXuEq27aLgQK5uLMohCenGGuGewOxSjBvYBqeG6B+Nqiblggdjnc+ZXDy+FNFpFzw76O3UBAROuXh6FoiAcf5g9eTvUgzy0nWg6I8cXHRUpg5bOVBCo+KDpFajOf23GgPme7RSQ+lacIENUgJ6gg1k6HjgOlqnLqip4tEuhv0hNEMXUD0clyXE3p6pZA0S2nnvTlXwLJEZWlb7cTQH1+USgTN4VhAenm/wea1OCAOmqo6fE1WCb9WSKBah+rbUWPWAmE2Rvk0ApiB45eOyNAzU8xcTvj8KvkKEoOaIYeHNA3ZuygAvFMUO0AAAAASUVORK5CYII="

    @Test func boundedSVGPreservesShapesMarkersStylesAndPlainForeignLabels() throws {
        let input = document("""
        <defs><marker id="arrow" markerWidth="5" markerHeight="5"><path d="M0 0 L5 2.5 L0 5Z"/></marker></defs>
        <style>#diagram .edge{stroke:#333;stroke-width:2px;filter:drop-shadow(1px 2px 2px rgba(185,185,185,1));}#diagram text.actor>tspan{fill:black;}@keyframes dash{to{stroke-dashoffset:0;}}</style>
        <path class="edge" marker-end="url(#arrow)" d="M0 0 L100 50"/>
        <foreignObject width="100" height="40"><div xmlns="http://www.w3.org/1999/xhtml" style="display:table-cell;vertical-align:middle"><span>Hello &amp; 你好 👋</span></div></foreignObject>
        """)
        let svg = try #require(MermaidSVG.validated(input))
        expectNoDifference(svg.width, 200)
        expectNoDifference(svg.height, 100)
        #expect(svg.markup.contains("marker-end=\"url(#arrow)\""))
        #expect(svg.markup.contains("Hello &amp; 你好 👋"))
        #expect(svg.markup.contains("@keyframes dash"))
        expectNoDifference(MermaidSVG.validated(svg.markup), svg)
    }

    @Test func htmlLineBreaksAreCanonicalAndRemainInsideLabels() throws {
        let source = document("<foreignObject><div xmlns=\"http://www.w3.org/1999/xhtml\"><p>交付<br>Ready<br/>Done</p></div></foreignObject>")
        let svg = try #require(MermaidSVG.validated(source))
        #expect(svg.markup.contains("交付<br/>Ready<br/>Done"))
        #expect(!svg.markup.contains("</br>"))
        expectNoDifference(MermaidSVG.validated(svg.markup), svg)
        let closed = try #require(MermaidSVG.validated(document("<foreignObject><div><br></br></div></foreignObject>")))
        #expect(closed.markup.contains("<br/>"))
    }

    @Test(arguments: [
        "<br><script>alert(1)</script>", "<br><img src=\"https://example.invalid/x\"/>",
        "<br><a href=\"https://example.invalid\">link</a>", "<br><iframe/>",
        "<br onload=\"alert(1)\">", "<br><span onclick=\"alert(1)\">x</span>",
        "<br>one</br>", "<br><b>x</b></br>"])
    func lineBreakNormalizationDoesNotAllowActiveOrNestedContent(body: String) {
        #expect(MermaidSVG.validated(document("<foreignObject><div xmlns=\"http://www.w3.org/1999/xhtml\">\(body)</div></foreignObject>")) == nil)
        #expect(MermaidSVG.validated(document("<br>")) == nil)
    }

    @Test func mathMLAnnotationsRemainPlainTextWithoutAnnotationXML() throws {
        let svg = try #require(MermaidSVG.validated(document("""
        <foreignObject><div xmlns="http://www.w3.org/1999/xhtml"><math xmlns="http://www.w3.org/1998/Math/MathML"><semantics><msup><mi>x</mi><mn>2</mn></msup><annotation encoding="application/x-tex">x^2 &lt; y</annotation></semantics></math></div></foreignObject>
        """)))
        #expect(svg.markup.contains("x^2 &lt; y"))
        #expect(MermaidSVG.validated(document("<foreignObject><div xmlns=\"http://www.w3.org/1999/xhtml\"><math xmlns=\"http://www.w3.org/1998/Math/MathML\"><annotation-xml encoding=\"text/html\"><script/></annotation-xml></math></div></foreignObject>")) == nil)
    }

    @Test func publicEngineInertIrregularitiesAreCanonicalizedWithoutAddingResourceTargets() throws {
        let svg = try #require(MermaidSVG.validated(document("""
        <style>#diagram [data-look="neo"] rect{stroke:url(#unused-gradient);}</style>
        <g id="node"><path id="node" style="undefined;;;undefined" d="M0 0 L1 1"/></g>
        """)))
        expectNoDifference(svg.markup.components(separatedBy: "id=\"node\"").count, 2)
        #expect(!svg.markup.contains("undefined"))
        #expect(svg.markup.contains("url(#unused-gradient)"))
        expectNoDifference(MermaidSVG.validated(svg.markup), svg)
    }

    @Test func journeySwitchLabelsAndOverflowRemainInertAndCanonical() throws {
        let svg = try #require(MermaidSVG.validated(document("""
        <g><switch><foreignObject width="100" height="40"><div class="task" style="display:table;height:100%;width:100%"><div class="label" style="display:table-cell;text-align:center;vertical-align:middle">Design &amp; review</div></div></foreignObject><text>Design &amp; review</text></switch></g>
        <circle cx="20" cy="30" r="15" overflow="visible"/>
        """)))
        #expect(svg.markup.contains("<switch>"))
        #expect(svg.markup.contains("overflow=\"visible\""))
        #expect(svg.markup.contains("Design &amp; review"))
        expectNoDifference(svg.markup.components(separatedBy: "xmlns=\"http://www.w3.org/1999/xhtml\"").count, 2)
        expectNoDifference(MermaidSVG.validated(svg.markup), svg)
    }

    @Test(arguments: ["brightness(0)", "brightness(1.2)", "brightness(120%)", "brightness(0%)", "brightness(200%)"])
    func boundedBrightnessFilterSupportsTimelineWithoutResources(value: String) throws {
        let svg = try #require(MermaidSVG.validated(document("<style>#diagram .eventWrapper{filter:\(value);}</style><g class=\"eventWrapper\" filter=\"\(value)\"><text>Delivery</text></g>")))
        #expect(svg.markup.contains("filter:\(value)"))
        expectNoDifference(MermaidSVG.validated(svg.markup), svg)
    }

    @Test func aSingleLocalFilterResolvesToItsBoundedDefinition() throws {
        let svg = try #require(MermaidSVG.validated(document("""
        <defs><filter id="shadow"><feDropShadow stdDeviation="2"/></filter></defs>
        <rect style="filter:url(#shadow)"/><rect filter="url(#shadow)"/>
        """)))
        #expect(svg.markup.contains("filter=\"url(#shadow)\""))
        expectNoDifference(MermaidSVG.validated(svg.markup), svg)
    }

    @Test(arguments: [
        "<script>globalThis.bad=true</script>", "<rect onclick=\"bad()\"/>", "<rect onLoad=\"bad()\"/>",
        "<image href=\"https://example.invalid/image\"/>", "<image href=\"data:image/svg+xml,bad\"/>",
        "<a href=\"javascript:bad()\"><text>Link</text></a>", "<use href=\"#node\"/>",
        "<animate attributeName=\"href\" values=\"https://example.invalid\"/>",
        "<foreignObject><img xmlns=\"http://www.w3.org/1999/xhtml\" src=\"https://example.invalid\"/></foreignObject>",
        "<foreignObject><iframe xmlns=\"http://www.w3.org/1999/xhtml\" src=\"about:blank\"/></foreignObject>",
        "<foreignObject><div xmlns=\"http://www.w3.org/1999/xhtml\"><form><input/></form></div></foreignObject>",
        "<foreignObject><div xmlns=\"http://www.w3.org/1999/xhtml\" contenteditable=\"true\"/></foreignObject>",
        "<switch><script>globalThis.bad=true</script></switch>",
        "<switch><foreignObject><div><img src=\"https://example.invalid/image\"/></div></foreignObject></switch>",
        "<switch requiredExtensions=\"https://example.invalid\"><text>Label</text></switch>",
        "<foreignObject><div xmlns=\"urn:foreign\">Label</div></foreignObject>",
        "<foreignObject><div><svg viewBox=\"0 0 1 1\"/></div></foreignObject>",
        "<foreignObject><div onclick=\"bad()\">Label</div></foreignObject>",
        "<circle overflow=\"url(https://example.invalid)\"/>", "<circle overflow=\"unknown\"/>",
        "<rect href=\"file:///private/fixture\"/>", "<g xml:base=\"https://example.invalid\"/>",
        "<foreignObject><div xmlns=\"http://www.w3.org/1999/xhtml\"><style>body{display:none}</style></div></foreignObject>",
        "<g xmlns=\"urn:foreign\"><rect/></g>", "<div/>", "<svg viewBox=\"0 0 1 1\"/>",
        "<rect xmlns:xlink=\"urn:foreign\"/>", "<svg:rect xmlns:svg=\"http://www.w3.org/2000/svg\"/>",
        "<rect id=\"bad id\"/>",
        "<path marker-end=\"url(#missing)\"/>", "<path fill=\"url(https://example.invalid)\"/>",
        "<rect fill=\"u&#114;l(https://example.invalid)\"/>", "<rect filter=\"url(data:image/svg+xml,bad)\"/>",
        "<rect style=\"background-image:url(https://example.invalid)\"/>",
        "<rect style=\"fill:var(--mermaid-font-family,url(//example.invalid))\"/>",
        "<rect style=\"fill:U R L(//example.invalid)\"/>",
        "<rect style=\"fill:u\\72l(https://example.invalid)\"/>",
        "<rect style=\"fill:u/**/rl(https://example.invalid)\"/>",
        "<rect style=\"width:expression(bad())\"/>", "<rect style=\"background:image-set('bad')\"/>",
        "<rect style=\"-moz-binding:url(bad)\"/>", "<rect style=\"behavior:url(bad)\"/>",
        "<style>@import 'https://example.invalid';</style>", "<style>@font-face{src:url(bad);}</style>",
        "<style>@media screen{rect{fill:red}}</style>",
        "<defs><marker id=\"cycle\"><path marker-end=\"url(#cycle)\"/></marker></defs>",
        "<style>rect{fill:red}broken</style>", "<style>rect{fill:red</style>",
        "<style><![CDATA[rect{fill:red}]]></style>", "<?xml-stylesheet href=\"https://example.invalid\"?>",
        "<!-- discarded comment -->", "<rect x=\"1e999\"/>", "<rect width=\"20001\"/>",
        "<rect style=\"font-size:1e999px\"/>", "<filter><feDropShadow stdDeviation=\"1000000\"/></filter>",
        "<rect style=\"filter:drop-shadow(1px 2px 1000000px black)\"/>",
        "<rect style=\"filter:drop-shadow(1px 2px 2px black) drop-shadow(1px 2px 1000000px black)\"/>",
        "<rect style=\"filter:brightness(200.1%)\"/>", "<rect style=\"filter:brightness(2.001)\"/>",
        "<rect style=\"filter:brightness(-1)\"/>", "<rect style=\"filter:brightness(1e999)\"/>",
        "<rect style=\"filter:brightness(nan)\"/>", "<rect style=\"filter:brightness(120%) brightness(120%)\"/>",
        "<rect style=\"filter:brightness(var(--mermaid-font-family))\"/>",
        "<rect style=\"filter:brightness(120%) url(https://example.invalid)\"/>",
        "<rect style=\"filter:drop-shadow(1px 2px 2px black) brightness(300%)\"/>",
        "<rect style=\"filter:drop-shadow(1px 2px 2px black) brightness(120%)\"/>",
        "<defs><filter id=\"shadow\"><feDropShadow stdDeviation=\"2\"/></filter></defs><rect style=\"filter:url(#shadow) brightness(300%)\"/>",
        "<defs><filter id=\"shadow\"><feDropShadow stdDeviation=\"2\"/></filter></defs><rect style=\"filter:url(#shadow) brightness(120%)\"/>",
        "<rect filter=\"brightness(300%)\"/>", "<rect filter=\"brightness(1e999)\"/>",
        "<rect filter=\"drop-shadow(1px 2px 1000000px black)\"/>",
        "<rect filter=\"drop-shadow(1px 2px 2px black) brightness(120%)\"/>"
    ])
    func activeAndResourceBearingOutputFailsClosed(body: String) {
        #expect(MermaidSVG.validated(document(body)) == nil, "Must reject: \(body)")
    }

    @Test(arguments: ["0 0 200 100 junk", "0 0 junk 200 100", "0 0 0 100", "0 0 -1 100", "0 0 20001 100", "0 0 inf 100", "0 0 nan 100", "1e999 0 100 100", "0 0 200"])
    func viewBoxMustHaveExactlyFourFiniteBoundedNumbers(box: String) {
        #expect(MermaidSVG.validated(document("", box: box)) == nil)
    }

    @Test func entitiesInputOutputTreeAndAttributeBudgetsFailClosed() throws {
        #expect(MermaidSVG.validated("<!DOCTYPE svg [<!ENTITY x SYSTEM 'file:///private/fixture'>]>" + document("<text>&x;</text>")) == nil)
        #expect(MermaidSVG.validated(document(String(repeating: " ", count: MermaidSVG.maximumBytes))) == nil)
        #expect(MermaidSVG.validated(document(String(repeating: "<g>", count: 128) + String(repeating: "</g>", count: 128))) == nil)
        #expect(MermaidSVG.validated(document(String(repeating: "<rect/>", count: 16_384))) == nil)
        #expect(MermaidSVG.validated(document("<rect data-label=\"" + String(repeating: "a", count: 65_537) + "\"/>")) == nil)
        let oversizedOutput = document(String(repeating: "<g/>", count: 10_000) + "<text>" + String(repeating: "&gt;", count: 510_000) + "</text>")
        #expect(oversizedOutput.utf8.count < MermaidSVG.maximumBytes)
        #expect(MermaidSVG.validated(oversizedOutput) == nil)
        #expect(MermaidSVG.validated(document("<text>&lt;/style&gt;&lt;script&gt;bad()&lt;/script&gt;</text>")) != nil)
    }

    private func document(_ body: String, box: String = "0 0 200 100") -> String {
        "<svg xmlns=\"http://www.w3.org/2000/svg\" id=\"diagram\" viewBox=\"\(box)\">\(body)</svg>"
    }
}
