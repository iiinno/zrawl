//! Trees of pages without a run of lexbor.
//!
//! The nodes have the layout of lexbor's, so the extractor reads both alike.
//! Text and values point into the page. The builder knows the tree rules that
//! most pages need, misnested ones too, and gives up at anything else: `parse` returns null and
//! the caller asks lexbor. A tree that it does return is the one lexbor builds;
//! the tests compare the two.

const std = @import("std");
const lxb = @import("c_lexbor.zig");
const names = @import("names.zig");
const scan = @import("scan.zig");

const Allocator = std.mem.Allocator;
const Node = lxb.Node;
const Element = lxb.Element;
const Error = error{ OutOfMemory, NotPlain };

/// What a start tag does to the tree. Tags that are not here only nest.
const Rule = enum {
    /// Only nests.
    plain,
    /// Closes an open paragraph. Its end tag closes what is open inside.
    block,
    heading,
    pre,
    item,
    definition,
    paragraph,
    /// Opens again after a block that closed around it.
    formatting,
    ruby_part,
    /// What is open around it does not open again inside.
    island,
    empty,
    rule,
    raw,
    rcdata,
    form,
    button,
    select,
    option,
    optgroup,
    table,
    caption,
    colgroup,
    col,
    rows,
    row,
    cell,
    svg,
    template,
    html,
    head,
    body,
    unsupported,
};

const Kind = struct {
    id: usize,
    rule: Rule = .plain,
    /// The search for an open element to close stops here.
    special: bool = false,
};

fn known(id: usize, rule: Rule, special: bool) Kind {
    return .{ .id = id, .rule = rule, .special = special };
}

const kinds = names.Table(Kind, .{
    .{ "a", known(0x06, .formatting, false) },                .{ "abbr", known(0x07, .plain, false) },
    .{ "acronym", known(0x08, .plain, false) },               .{ "address", known(0x09, .block, true) },
    .{ "applet", known(0x11, .island, true) },                .{ "area", known(0x12, .empty, true) },
    .{ "article", known(0x13, .block, true) },                .{ "aside", known(0x14, .block, true) },
    .{ "audio", known(0x15, .plain, false) },                 .{ "b", known(0x16, .formatting, false) },
    .{ "base", known(0x17, .empty, true) },                   .{ "basefont", known(0x18, .unsupported, true) },
    .{ "bdi", known(0x19, .plain, false) },                   .{ "bdo", known(0x1a, .plain, false) },
    .{ "bgsound", known(0x1b, .unsupported, true) },          .{ "big", known(0x1c, .formatting, false) },
    .{ "blink", known(0x1d, .plain, false) },                 .{ "blockquote", known(0x1e, .block, true) },
    .{ "body", known(0x1f, .body, true) },                    .{ "br", known(0x20, .empty, true) },
    .{ "button", known(0x21, .button, true) },                .{ "canvas", known(0x22, .plain, false) },
    .{ "caption", known(0x23, .caption, true) },              .{ "center", known(0x24, .block, true) },
    .{ "cite", known(0x25, .plain, false) },                  .{ "code", known(0x27, .formatting, false) },
    .{ "col", known(0x28, .col, true) },                      .{ "colgroup", known(0x29, .colgroup, true) },
    .{ "data", known(0x2a, .plain, false) },                  .{ "datalist", known(0x2b, .plain, false) },
    .{ "dd", known(0x2c, .definition, true) },                .{ "del", known(0x2d, .plain, false) },
    .{ "details", known(0x2f, .block, true) },                .{ "dfn", known(0x30, .plain, false) },
    .{ "dialog", known(0x31, .block, false) },                .{ "dir", known(0x32, .block, true) },
    .{ "div", known(0x33, .block, true) },                    .{ "dl", known(0x34, .block, true) },
    .{ "dt", known(0x35, .definition, true) },                .{ "em", known(0x36, .formatting, false) },
    .{ "embed", known(0x37, .empty, true) },                  .{ "fieldset", known(0x51, .block, true) },
    .{ "figcaption", known(0x52, .block, true) },             .{ "figure", known(0x53, .block, true) },
    .{ "font", known(0x54, .formatting, false) },             .{ "footer", known(0x55, .block, true) },
    .{ "form", known(0x57, .form, true) },                    .{ "frame", known(0x58, .unsupported, true) },
    .{ "frameset", known(0x59, .unsupported, true) },         .{ "h1", known(0x5b, .heading, true) },
    .{ "h2", known(0x5c, .heading, true) },                   .{ "h3", known(0x5d, .heading, true) },
    .{ "h4", known(0x5e, .heading, true) },                   .{ "h5", known(0x5f, .heading, true) },
    .{ "h6", known(0x60, .heading, true) },                   .{ "head", known(0x61, .head, true) },
    .{ "header", known(0x62, .block, true) },                 .{ "hgroup", known(0x63, .block, true) },
    .{ "hr", known(0x64, .rule, true) },                      .{ "html", known(0x65, .html, true) },
    .{ "i", known(0x66, .formatting, false) },                .{ "iframe", known(0x67, .raw, true) },
    .{ "image", known(0x68, .unsupported, true) },            .{ "img", known(0x69, .empty, true) },
    .{ "input", known(0x6a, .empty, true) },                  .{ "ins", known(0x6b, .plain, false) },
    .{ "isindex", known(0x6c, .unsupported, true) },          .{ "kbd", known(0x6d, .plain, false) },
    .{ "keygen", known(0x6e, .unsupported, true) },           .{ "label", known(0x6f, .plain, false) },
    .{ "legend", known(0x70, .plain, false) },                .{ "li", known(0x71, .item, true) },
    .{ "link", known(0x73, .empty, true) },                   .{ "listing", known(0x74, .unsupported, true) },
    .{ "main", known(0x75, .block, true) },                   .{ "map", known(0x77, .plain, false) },
    .{ "mark", known(0x78, .plain, false) },                  .{ "marquee", known(0x79, .island, true) },
    .{ "math", known(0x7a, .unsupported, false) },            .{ "menu", known(0x7b, .block, true) },
    .{ "meta", known(0x7c, .empty, true) },                   .{ "meter", known(0x7d, .plain, false) },
    .{ "nav", known(0x86, .block, true) },                    .{ "nobr", known(0x88, .formatting, false) },
    .{ "noembed", known(0x89, .unsupported, true) },          .{ "noframes", known(0x8a, .unsupported, true) },
    .{ "noscript", known(0x8b, .plain, true) },               .{ "object", known(0x8c, .island, true) },
    .{ "ol", known(0x8d, .block, true) },                     .{ "optgroup", known(0x8e, .optgroup, false) },
    .{ "option", known(0x8f, .option, false) },               .{ "output", known(0x90, .plain, false) },
    .{ "p", known(0x91, .paragraph, true) },                  .{ "param", known(0x92, .empty, true) },
    .{ "picture", known(0x94, .plain, false) },               .{ "plaintext", known(0x95, .unsupported, true) },
    .{ "pre", known(0x96, .pre, true) },                      .{ "progress", known(0x97, .plain, false) },
    .{ "q", known(0x98, .plain, false) },                     .{ "rb", known(0x9a, .ruby_part, false) },
    .{ "rp", known(0x9b, .ruby_part, false) },                .{ "rt", known(0x9c, .ruby_part, false) },
    .{ "rtc", known(0x9d, .ruby_part, false) },               .{ "ruby", known(0x9e, .plain, false) },
    .{ "s", known(0x9f, .formatting, false) },                .{ "samp", known(0xa0, .plain, false) },
    .{ "script", known(0xa1, .raw, true) },                   .{ "search", known(0xa2, .block, true) },
    .{ "section", known(0xa3, .block, true) },                .{ "select", known(0xa4, .select, true) },
    .{ "selectedcontent", known(0xa5, .unsupported, false) }, .{ "slot", known(0xa6, .plain, false) },
    .{ "small", known(0xa7, .formatting, false) },            .{ "source", known(0xa8, .empty, true) },
    .{ "spacer", known(0xa9, .plain, false) },                .{ "span", known(0xaa, .plain, false) },
    .{ "strike", known(0xab, .formatting, false) },           .{ "strong", known(0xac, .formatting, false) },
    .{ "style", known(0xad, .raw, true) },                    .{ "sub", known(0xae, .plain, false) },
    .{ "summary", known(0xaf, .block, true) },                .{ "sup", known(0xb0, .plain, false) },
    .{ "svg", known(0xb1, .svg, false) },                     .{ "table", known(0xb2, .table, true) },
    .{ "tbody", known(0xb3, .rows, true) },                   .{ "td", known(0xb4, .cell, true) },
    .{ "template", known(0xb5, .template, true) },            .{ "textarea", known(0xb6, .rcdata, true) },
    .{ "tfoot", known(0xb8, .rows, true) },                   .{ "th", known(0xb9, .cell, true) },
    .{ "thead", known(0xba, .rows, true) },                   .{ "time", known(0xbb, .plain, false) },
    .{ "title", known(0xbc, .rcdata, true) },                 .{ "tr", known(0xbd, .row, true) },
    .{ "track", known(0xbe, .empty, true) },                  .{ "tt", known(0xbf, .formatting, false) },
    .{ "u", known(0xc0, .formatting, false) },                .{ "ul", known(0xc1, .block, true) },
    .{ "var", known(0xc2, .plain, false) },                   .{ "video", known(0xc3, .plain, false) },
    .{ "wbr", known(0xc4, .empty, true) },                    .{ "xmp", known(0xc5, .unsupported, true) },
});

/// Start tags that end an inline SVG.
const leaves_svg = std.StaticStringMap(void).initComptime(.{
    .{"b"},      .{"big"},           .{"blockquote"}, .{"body"},  .{"br"},  .{"center"}, .{"code"}, .{"dd"},   .{"div"},
    .{"dl"},     .{"dt"},            .{"em"},         .{"embed"}, .{"h1"},  .{"h2"},     .{"h3"},   .{"h4"},   .{"h5"},
    .{"h6"},     .{"head"},          .{"hr"},         .{"i"},     .{"img"}, .{"li"},     .{"menu"}, .{"meta"}, .{"nobr"},
    .{"ol"},     .{"p"},             .{"pre"},        .{"ruby"},  .{"s"},   .{"small"},  .{"span"}, .{"sub"},  .{"sup"},
    .{"strong"}, .{"strike"},        .{"table"},      .{"tt"},    .{"u"},   .{"ul"},     .{"var"},  .{"font"}, .{"listing"},
    // Lexbor reads these by other rules.
    .{"script"}, .{"foreignobject"}, .{"math"},       .{"a"},
});

const entities = std.StaticStringMap([]const u8).initComptime(.{
    .{ "AElig", "\u{c6}" },
    .{ "AMP", "&" },
    .{ "Aacute", "\u{c1}" },
    .{ "Abreve", "\u{102}" },
    .{ "Acirc", "\u{c2}" },
    .{ "Agrave", "\u{c0}" },
    .{ "Alpha", "\u{391}" },
    .{ "Aogon", "\u{104}" },
    .{ "Aring", "\u{c5}" },
    .{ "Atilde", "\u{c3}" },
    .{ "Auml", "\u{c4}" },
    .{ "Beta", "\u{392}" },
    .{ "COPY", "\u{a9}" },
    .{ "Cacute", "\u{106}" },
    .{ "Ccaron", "\u{10c}" },
    .{ "Ccedil", "\u{c7}" },
    .{ "Chi", "\u{3a7}" },
    .{ "Dagger", "\u{2021}" },
    .{ "Dcaron", "\u{10e}" },
    .{ "Delta", "\u{394}" },
    .{ "ETH", "\u{d0}" },
    .{ "Eacute", "\u{c9}" },
    .{ "Ecaron", "\u{11a}" },
    .{ "Ecirc", "\u{ca}" },
    .{ "Egrave", "\u{c8}" },
    .{ "Eogon", "\u{118}" },
    .{ "Epsilon", "\u{395}" },
    .{ "Eta", "\u{397}" },
    .{ "Euml", "\u{cb}" },
    .{ "GT", ">" },
    .{ "Gamma", "\u{393}" },
    .{ "Gbreve", "\u{11e}" },
    .{ "Hat", "^" },
    .{ "Iacute", "\u{cd}" },
    .{ "Icirc", "\u{ce}" },
    .{ "Idot", "\u{130}" },
    .{ "Igrave", "\u{cc}" },
    .{ "Iota", "\u{399}" },
    .{ "Iuml", "\u{cf}" },
    .{ "Kappa", "\u{39a}" },
    .{ "LT", "<" },
    .{ "Lambda", "\u{39b}" },
    .{ "Lstrok", "\u{141}" },
    .{ "Mu", "\u{39c}" },
    .{ "Nacute", "\u{143}" },
    .{ "NewLine", "\n" },
    .{ "NonBreakingSpace", "\u{a0}" },
    .{ "Ntilde", "\u{d1}" },
    .{ "Nu", "\u{39d}" },
    .{ "OElig", "\u{152}" },
    .{ "Oacute", "\u{d3}" },
    .{ "Ocirc", "\u{d4}" },
    .{ "Odblac", "\u{150}" },
    .{ "Ograve", "\u{d2}" },
    .{ "Omega", "\u{3a9}" },
    .{ "Omicron", "\u{39f}" },
    .{ "Oslash", "\u{d8}" },
    .{ "Otilde", "\u{d5}" },
    .{ "Ouml", "\u{d6}" },
    .{ "Phi", "\u{3a6}" },
    .{ "Pi", "\u{3a0}" },
    .{ "Prime", "\u{2033}" },
    .{ "Psi", "\u{3a8}" },
    .{ "QUOT", "\"" },
    .{ "REG", "\u{ae}" },
    .{ "Rcaron", "\u{158}" },
    .{ "Rho", "\u{3a1}" },
    .{ "Sacute", "\u{15a}" },
    .{ "Scaron", "\u{160}" },
    .{ "Scedil", "\u{15e}" },
    .{ "Sigma", "\u{3a3}" },
    .{ "THORN", "\u{de}" },
    .{ "Tab", "\t" },
    .{ "Tau", "\u{3a4}" },
    .{ "Tcedil", "\u{162}" },
    .{ "Theta", "\u{398}" },
    .{ "Uacute", "\u{da}" },
    .{ "Ucirc", "\u{db}" },
    .{ "Udblac", "\u{170}" },
    .{ "Ugrave", "\u{d9}" },
    .{ "Upsilon", "\u{3a5}" },
    .{ "Uring", "\u{16e}" },
    .{ "Uuml", "\u{dc}" },
    .{ "Xi", "\u{39e}" },
    .{ "Yacute", "\u{dd}" },
    .{ "Yuml", "\u{178}" },
    .{ "Zacute", "\u{179}" },
    .{ "Zcaron", "\u{17d}" },
    .{ "Zdot", "\u{17b}" },
    .{ "ZeroWidthSpace", "\u{200b}" },
    .{ "Zeta", "\u{396}" },
    .{ "aacute", "\u{e1}" },
    .{ "abreve", "\u{103}" },
    .{ "acirc", "\u{e2}" },
    .{ "acute", "\u{b4}" },
    .{ "aelig", "\u{e6}" },
    .{ "agrave", "\u{e0}" },
    .{ "alefsym", "\u{2135}" },
    .{ "alpha", "\u{3b1}" },
    .{ "amacr", "\u{101}" },
    .{ "amp", "&" },
    .{ "and", "\u{2227}" },
    .{ "ang", "\u{2220}" },
    .{ "aogon", "\u{105}" },
    .{ "ap", "\u{2248}" },
    .{ "apos", "'" },
    .{ "approx", "\u{2248}" },
    .{ "aring", "\u{e5}" },
    .{ "ast", "*" },
    .{ "asymp", "\u{2248}" },
    .{ "atilde", "\u{e3}" },
    .{ "auml", "\u{e4}" },
    .{ "bdquo", "\u{201e}" },
    .{ "beta", "\u{3b2}" },
    .{ "bigstar", "\u{2605}" },
    .{ "blank", "\u{2423}" },
    .{ "boxh", "\u{2500}" },
    .{ "brvbar", "\u{a6}" },
    .{ "bsol", "\\" },
    .{ "bull", "\u{2022}" },
    .{ "bullet", "\u{2022}" },
    .{ "cacute", "\u{107}" },
    .{ "cap", "\u{2229}" },
    .{ "caps", "\u{2229}\u{fe00}" },
    .{ "caret", "\u{2041}" },
    .{ "ccaron", "\u{10d}" },
    .{ "ccedil", "\u{e7}" },
    .{ "cedil", "\u{b8}" },
    .{ "cent", "\u{a2}" },
    .{ "centerdot", "\u{b7}" },
    .{ "check", "\u{2713}" },
    .{ "checkmark", "\u{2713}" },
    .{ "chi", "\u{3c7}" },
    .{ "cir", "\u{25cb}" },
    .{ "circ", "\u{2c6}" },
    .{ "clubs", "\u{2663}" },
    .{ "colon", ":" },
    .{ "comma", "," },
    .{ "commat", "@" },
    .{ "cong", "\u{2245}" },
    .{ "copy", "\u{a9}" },
    .{ "copysr", "\u{2117}" },
    .{ "crarr", "\u{21b5}" },
    .{ "cross", "\u{2717}" },
    .{ "cup", "\u{222a}" },
    .{ "curren", "\u{a4}" },
    .{ "dArr", "\u{21d3}" },
    .{ "dagger", "\u{2020}" },
    .{ "darr", "\u{2193}" },
    .{ "dash", "\u{2010}" },
    .{ "dcaron", "\u{10f}" },
    .{ "deg", "\u{b0}" },
    .{ "delta", "\u{3b4}" },
    .{ "diams", "\u{2666}" },
    .{ "divide", "\u{f7}" },
    .{ "dollar", "$" },
    .{ "dtri", "\u{25bf}" },
    .{ "dtrif", "\u{25be}" },
    .{ "eacute", "\u{e9}" },
    .{ "ecaron", "\u{11b}" },
    .{ "ecirc", "\u{ea}" },
    .{ "egrave", "\u{e8}" },
    .{ "emacr", "\u{113}" },
    .{ "empty", "\u{2205}" },
    .{ "emsp", "\u{2003}" },
    .{ "emsp13", "\u{2004}" },
    .{ "emsp14", "\u{2005}" },
    .{ "ensp", "\u{2002}" },
    .{ "eogon", "\u{119}" },
    .{ "epsilon", "\u{3b5}" },
    .{ "equals", "=" },
    .{ "equiv", "\u{2261}" },
    .{ "eta", "\u{3b7}" },
    .{ "eth", "\u{f0}" },
    .{ "euml", "\u{eb}" },
    .{ "euro", "\u{20ac}" },
    .{ "excl", "!" },
    .{ "exist", "\u{2203}" },
    .{ "female", "\u{2640}" },
    .{ "fnof", "\u{192}" },
    .{ "forall", "\u{2200}" },
    .{ "frac12", "\u{bd}" },
    .{ "frac13", "\u{2153}" },
    .{ "frac14", "\u{bc}" },
    .{ "frac18", "\u{215b}" },
    .{ "frac23", "\u{2154}" },
    .{ "frac34", "\u{be}" },
    .{ "frac38", "\u{215c}" },
    .{ "frac58", "\u{215d}" },
    .{ "frac78", "\u{215e}" },
    .{ "frasl", "\u{2044}" },
    .{ "gamma", "\u{3b3}" },
    .{ "gbreve", "\u{11f}" },
    .{ "ge", "\u{2265}" },
    .{ "grave", "`" },
    .{ "gt", ">" },
    .{ "hArr", "\u{21d4}" },
    .{ "hairsp", "\u{200a}" },
    .{ "half", "\u{bd}" },
    .{ "harr", "\u{2194}" },
    .{ "hearts", "\u{2665}" },
    .{ "hellip", "\u{2026}" },
    .{ "horbar", "\u{2015}" },
    .{ "hyphen", "\u{2010}" },
    .{ "iacute", "\u{ed}" },
    .{ "icirc", "\u{ee}" },
    .{ "iexcl", "\u{a1}" },
    .{ "igrave", "\u{ec}" },
    .{ "imacr", "\u{12b}" },
    .{ "image", "\u{2111}" },
    .{ "imath", "\u{131}" },
    .{ "infin", "\u{221e}" },
    .{ "inodot", "\u{131}" },
    .{ "int", "\u{222b}" },
    .{ "iota", "\u{3b9}" },
    .{ "iquest", "\u{bf}" },
    .{ "isin", "\u{2208}" },
    .{ "iuml", "\u{ef}" },
    .{ "kappa", "\u{3ba}" },
    .{ "lArr", "\u{21d0}" },
    .{ "lambda", "\u{3bb}" },
    .{ "lang", "\u{27e8}" },
    .{ "laquo", "\u{ab}" },
    .{ "larr", "\u{2190}" },
    .{ "lbrace", "{" },
    .{ "lbrack", "[" },
    .{ "lceil", "\u{2308}" },
    .{ "lcub", "{" },
    .{ "ldquo", "\u{201c}" },
    .{ "ldquor", "\u{201e}" },
    .{ "le", "\u{2264}" },
    .{ "leftarrow", "\u{2190}" },
    .{ "lfloor", "\u{230a}" },
    .{ "lowast", "\u{2217}" },
    .{ "lowbar", "_" },
    .{ "loz", "\u{25ca}" },
    .{ "lpar", "(" },
    .{ "lrm", "\u{200e}" },
    .{ "lsaquo", "\u{2039}" },
    .{ "lsqb", "[" },
    .{ "lsquo", "\u{2018}" },
    .{ "lstrok", "\u{142}" },
    .{ "lt", "<" },
    .{ "ltri", "\u{25c3}" },
    .{ "ltrif", "\u{25c2}" },
    .{ "macr", "\u{af}" },
    .{ "male", "\u{2642}" },
    .{ "malt", "\u{2720}" },
    .{ "map", "\u{21a6}" },
    .{ "mdash", "\u{2014}" },
    .{ "micro", "\u{b5}" },
    .{ "middot", "\u{b7}" },
    .{ "minus", "\u{2212}" },
    .{ "mldr", "\u{2026}" },
    .{ "mu", "\u{3bc}" },
    .{ "nabla", "\u{2207}" },
    .{ "nacute", "\u{144}" },
    .{ "natural", "\u{266e}" },
    .{ "nbsp", "\u{a0}" },
    .{ "ncaron", "\u{148}" },
    .{ "ndash", "\u{2013}" },
    .{ "ne", "\u{2260}" },
    .{ "nequiv", "\u{2262}" },
    .{ "ni", "\u{220b}" },
    .{ "nldr", "\u{2025}" },
    .{ "not", "\u{ac}" },
    .{ "notin", "\u{2209}" },
    .{ "nsub", "\u{2284}" },
    .{ "ntilde", "\u{f1}" },
    .{ "nu", "\u{3bd}" },
    .{ "num", "#" },
    .{ "numero", "\u{2116}" },
    .{ "numsp", "\u{2007}" },
    .{ "nvgt", ">\u{20d2}" },
    .{ "oacute", "\u{f3}" },
    .{ "ocirc", "\u{f4}" },
    .{ "odblac", "\u{151}" },
    .{ "oelig", "\u{153}" },
    .{ "ograve", "\u{f2}" },
    .{ "oline", "\u{203e}" },
    .{ "omacr", "\u{14d}" },
    .{ "omega", "\u{3c9}" },
    .{ "omicron", "\u{3bf}" },
    .{ "oplus", "\u{2295}" },
    .{ "or", "\u{2228}" },
    .{ "ordf", "\u{aa}" },
    .{ "ordm", "\u{ba}" },
    .{ "oslash", "\u{f8}" },
    .{ "otilde", "\u{f5}" },
    .{ "otimes", "\u{2297}" },
    .{ "ouml", "\u{f6}" },
    .{ "para", "\u{b6}" },
    .{ "part", "\u{2202}" },
    .{ "percnt", "%" },
    .{ "period", "." },
    .{ "permil", "\u{2030}" },
    .{ "perp", "\u{22a5}" },
    .{ "phi", "\u{3c6}" },
    .{ "phone", "\u{260e}" },
    .{ "pi", "\u{3c0}" },
    .{ "piv", "\u{3d6}" },
    .{ "plus", "+" },
    .{ "plusmn", "\u{b1}" },
    .{ "pound", "\u{a3}" },
    .{ "prime", "\u{2032}" },
    .{ "prod", "\u{220f}" },
    .{ "prop", "\u{221d}" },
    .{ "psi", "\u{3c8}" },
    .{ "puncsp", "\u{2008}" },
    .{ "quest", "?" },
    .{ "quot", "\"" },
    .{ "rArr", "\u{21d2}" },
    .{ "radic", "\u{221a}" },
    .{ "rang", "\u{27e9}" },
    .{ "raquo", "\u{bb}" },
    .{ "rarr", "\u{2192}" },
    .{ "rarrw", "\u{219d}" },
    .{ "rbrace", "}" },
    .{ "rbrack", "]" },
    .{ "rcaron", "\u{159}" },
    .{ "rceil", "\u{2309}" },
    .{ "rcub", "}" },
    .{ "rdquo", "\u{201d}" },
    .{ "real", "\u{211c}" },
    .{ "reg", "\u{ae}" },
    .{ "rfloor", "\u{230b}" },
    .{ "rho", "\u{3c1}" },
    .{ "rightarrow", "\u{2192}" },
    .{ "rlm", "\u{200f}" },
    .{ "rpar", ")" },
    .{ "rsaquo", "\u{203a}" },
    .{ "rsqb", "]" },
    .{ "rsquo", "\u{2019}" },
    .{ "rsquor", "\u{2019}" },
    .{ "rtri", "\u{25b9}" },
    .{ "rtrif", "\u{25b8}" },
    .{ "sacute", "\u{15b}" },
    .{ "sbquo", "\u{201a}" },
    .{ "scaron", "\u{161}" },
    .{ "scedil", "\u{15f}" },
    .{ "sdot", "\u{22c5}" },
    .{ "sect", "\u{a7}" },
    .{ "semi", ";" },
    .{ "sext", "\u{2736}" },
    .{ "sharp", "\u{266f}" },
    .{ "shy", "\u{ad}" },
    .{ "sigma", "\u{3c3}" },
    .{ "sigmaf", "\u{3c2}" },
    .{ "sim", "\u{223c}" },
    .{ "sol", "/" },
    .{ "spades", "\u{2660}" },
    .{ "squ", "\u{25a1}" },
    .{ "square", "\u{25a1}" },
    .{ "star", "\u{2606}" },
    .{ "starf", "\u{2605}" },
    .{ "sub", "\u{2282}" },
    .{ "sube", "\u{2286}" },
    .{ "sum", "\u{2211}" },
    .{ "sung", "\u{266a}" },
    .{ "sup", "\u{2283}" },
    .{ "sup1", "\u{b9}" },
    .{ "sup2", "\u{b2}" },
    .{ "sup3", "\u{b3}" },
    .{ "supe", "\u{2287}" },
    .{ "szlig", "\u{df}" },
    .{ "target", "\u{2316}" },
    .{ "tau", "\u{3c4}" },
    .{ "tcaron", "\u{165}" },
    .{ "tcedil", "\u{163}" },
    .{ "telrec", "\u{2315}" },
    .{ "there4", "\u{2234}" },
    .{ "theta", "\u{3b8}" },
    .{ "thetasym", "\u{3d1}" },
    .{ "thinsp", "\u{2009}" },
    .{ "thorn", "\u{fe}" },
    .{ "tilde", "\u{2dc}" },
    .{ "times", "\u{d7}" },
    .{ "trade", "\u{2122}" },
    .{ "triangleright", "\u{25b9}" },
    .{ "uArr", "\u{21d1}" },
    .{ "uacute", "\u{fa}" },
    .{ "uarr", "\u{2191}" },
    .{ "ucirc", "\u{fb}" },
    .{ "udblac", "\u{171}" },
    .{ "ugrave", "\u{f9}" },
    .{ "umacr", "\u{16b}" },
    .{ "uml", "\u{a8}" },
    .{ "upsih", "\u{3d2}" },
    .{ "upsilon", "\u{3c5}" },
    .{ "uring", "\u{16f}" },
    .{ "utri", "\u{25b5}" },
    .{ "utrif", "\u{25b4}" },
    .{ "uuml", "\u{fc}" },
    .{ "verbar", "|" },
    .{ "vert", "|" },
    .{ "weierp", "\u{2118}" },
    .{ "xi", "\u{3be}" },
    .{ "yacute", "\u{fd}" },
    .{ "yen", "\u{a5}" },
    .{ "yuml", "\u{ff}" },
    .{ "zacute", "\u{17a}" },
    .{ "zcaron", "\u{17e}" },
    .{ "zdot", "\u{17c}" },
    .{ "zeta", "\u{3b6}" },
    .{ "zwj", "\u{200d}" },
    .{ "zwnj", "\u{200c}" },
});

/// The names that also count without the semicolon.
const old_entities = [_][]const u8{
    "AElig",
    "AMP",
    "Aacute",
    "Acirc",
    "Agrave",
    "Aring",
    "Atilde",
    "Auml",
    "COPY",
    "Ccedil",
    "ETH",
    "Eacute",
    "Ecirc",
    "Egrave",
    "Euml",
    "GT",
    "Iacute",
    "Icirc",
    "Igrave",
    "Iuml",
    "LT",
    "Ntilde",
    "Oacute",
    "Ocirc",
    "Ograve",
    "Oslash",
    "Otilde",
    "Ouml",
    "QUOT",
    "REG",
    "THORN",
    "Uacute",
    "Ucirc",
    "Ugrave",
    "Uuml",
    "Yacute",
    "aacute",
    "acirc",
    "acute",
    "aelig",
    "agrave",
    "amp",
    "aring",
    "atilde",
    "auml",
    "brvbar",
    "ccedil",
    "cedil",
    "cent",
    "copy",
    "curren",
    "deg",
    "divide",
    "eacute",
    "ecirc",
    "egrave",
    "eth",
    "euml",
    "frac12",
    "frac14",
    "frac34",
    "gt",
    "iacute",
    "icirc",
    "iexcl",
    "igrave",
    "iquest",
    "iuml",
    "laquo",
    "lt",
    "macr",
    "micro",
    "middot",
    "nbsp",
    "not",
    "ntilde",
    "oacute",
    "ocirc",
    "ograve",
    "ordf",
    "ordm",
    "oslash",
    "otilde",
    "ouml",
    "para",
    "plusmn",
    "pound",
    "quot",
    "raquo",
    "reg",
    "sect",
    "shy",
    "sup1",
    "sup2",
    "sup3",
    "szlig",
    "thorn",
    "times",
    "uacute",
    "ucirc",
    "ugrave",
    "uml",
    "uuml",
    "yacute",
    "yen",
    "yuml",
};

/// The longest of them that the text begins with.
fn oldEntity(text: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (old_entities) |name| if (std.mem.startsWith(u8, text, name) and (found == null or found.?.len < name.len)) {
        found = name;
    };
    return found;
}

/// The attributes that somebody reads. One takes 160 bytes in the tree, and most of a page's are for its
/// scripts, so the others are left out.
const attr_ids = names.Table(usize, ids: {
    const own = [_][]const u8{
        "hidden", "aria-hidden", "role",    "itemprop", "itemtype",  "property",      "name",       "content", "type",
        "start",  "value",       "alttext", "encoding", "display",   "src",           "data-src",   "lang",    "xml:lang",
        "rel",    "datetime",    "colspan", "rowspan",  "data-lang", "data-language", "http-equiv",
    };
    var list: [own.len + 5]struct { []const u8, usize } = undefined;
    for (list[0..own.len], own, 0x1000..) |*entry, name, id| entry.* = .{ name, id };
    list[own.len..].* = .{
        .{ "class", lxb.attr_class }, .{ "id", lxb.attr_id }, .{ "style", lxb.attr_style }, .{ "href", lxb.attr_href }, .{ "alt", lxb.attr_alt },
    };
    break :ids list;
});

pub fn attrId(name: []const u8) ?usize {
    return attr_ids.get(name);
}

const head_tags = [_][]const u8{ "meta", "link", "base", "title", "style", "script", "template" };

const Mode = enum { before_html, before_head, in_head, head_noscript, after_head, in_body, after_body, after_html };

const Open = struct { node: *Node, name: []const u8, kind: Kind, in_svg: bool = false };

const max_open = 512;

/// What a tree may hold, to save the walks that look for it.
pub const Notes = struct {
    /// A text that is long enough for a script or a style sheet and has a brace.
    may_have_programs: bool = true,
    /// An id such as `S:0`, which React gives to the parts that it streams.
    may_have_segments: bool = true,
};

/// An element of the list that lexbor calls the active formatting elements: it opens again
/// where something else has closed it. Without an element, a border that hides those before it.
const Format = struct { element: ?*Element = null, name: []const u8 = "", kind: Kind = .{ .id = 0 }, tag: []const u8 = "" };

const max_formats = 128;

/// The tree with its nodes in `arena`, or null when the page needs lexbor.
/// `skipped` says which scripts, styles and SVGs to leave empty (`extract.RawTexts`).
/// `notes` says afterwards what is in the tree.
pub fn parse(arena: Allocator, html: []const u8, marks: scan.Marks, notes: *Notes, comptime skipped: type) error{OutOfMemory}!?*Node {
    if (marks.has_nul) return null;
    var builder: Builder = .{ .arena = arena, .html = html, .document = undefined, .has_returns = marks.has_returns, .notes = notes };
    notes.* = .{ .may_have_programs = false, .may_have_segments = false };
    const document = try arena.create(Node);
    document.* = emptyNode(.document, 0x03);
    builder.document = document;
    builder.run(skipped) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotPlain => return null,
    };
    return document;
}

fn emptyNode(kind: lxb.NodeType, id: usize) Node {
    var node = std.mem.zeroes(Node);
    node.type = kind;
    node.local_name = id;
    return node;
}

/// Old pages number these signs as Windows does, and browsers follow them.
const old_signs = [_]u21{
    0x20ac, 0,      0x201a, 0x0192, 0x201e, 0x2026, 0x2020, 0x2021, 0x02c6, 0x2030, 0x0160, 0x2039, 0x0152, 0, 0x017d, 0,
    0,      0x2018, 0x2019, 0x201c, 0x201d, 0x2022, 0x2013, 0x2014, 0x02dc, 0x2122, 0x0161, 0x203a, 0x0153, 0, 0x017e, 0x0178,
};

fn emptyElement(id: usize) Element {
    var element = std.mem.zeroes(Element);
    element.node.type = .element;
    element.node.local_name = id;
    return element;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == '\r' or c == 0x0c;
}

fn isBlank(text: []const u8) bool {
    for (text) |c| if (!isSpace(c)) return false;
    return true;
}

const Builder = struct {
    arena: Allocator,
    html: []const u8,
    at: usize = 0,
    /// Whether there are line ends of `\r\n` or `\r`.
    has_returns: bool,
    notes: *Notes,
    /// Room for the next nodes.
    room: []align(8) u8 = &.{},
    document: *Node,
    root: ?*Node = null,
    mode: Mode = .before_html,
    open: [max_open]Open = undefined,
    depth: usize = 0,
    head: ?*Node = null,
    /// The form that has not met its end tag.
    form: ?*Node = null,
    formats: [max_formats]Format = undefined,
    formats_len: usize = 0,
    /// A table closes a paragraph unless the page is from before the standards.
    table_closes_paragraph: ?bool = false,

    /// A page has thousands of nodes, and the arena takes a lock-free path for each piece.
    fn make(self: *Builder, comptime T: type) Error!*T {
        comptime std.debug.assert(@alignOf(T) == 8 and @sizeOf(T) % 8 == 0);
        if (self.room.len < @sizeOf(T)) self.room = try self.arena.alignedAlloc(u8, .@"8", 32 * 1024);
        const place: *T = @ptrCast(self.room[0..@sizeOf(T)]);
        self.room = @alignCast(self.room[@sizeOf(T)..]);
        return place;
    }

    fn run(self: *Builder, comptime skipped: type) Error!void {
        const html = self.html;
        if (std.mem.startsWith(u8, html, "\xef\xbb\xbf")) self.at = 3;
        while (self.at < html.len) {
            if (html[self.at] != '<') {
                try self.text();
                continue;
            }
            const rest = html[self.at + 1 ..];
            if (rest.len == 0) return error.NotPlain;
            switch (rest[0]) {
                'a'...'z', 'A'...'Z' => try self.startTag(skipped),
                '/' => try self.endTag(),
                '!' => try self.markup(rest),
                '?' => try self.bogusComment(self.at + 1),
                else => try self.text(),
            }
        }
        try self.beginBody();
    }

    /// The elements that the page has left out up to its body.
    fn beginBody(self: *Builder) Error!void {
        sw: switch (self.mode) {
            .before_html => {
                try self.pushImplied("html");
                self.root = self.current().node;
                append(self.document, self.root.?);
                self.mode = .before_head;
                continue :sw .before_head;
            },
            .before_head => {
                try self.pushImplied("head");
                self.head = self.current().node;
                continue :sw .in_head;
            },
            .in_head, .head_noscript, .after_head => {
                self.depth = 1;
                try self.pushImplied("body");
                self.mode = .in_body;
            },
            .in_body, .after_body, .after_html => {},
        }
    }

    /// The text up to the first `<` that begins a tag or a comment.
    fn textRun(self: *Builder) Error!struct { raw: []const u8, has_marks: bool } {
        const html = self.html;
        const start = self.at;
        var from = start;
        var has_marks = false;
        self.at = while (scan.findByteNoting(html, from, '<', '&')) |found| {
            has_marks = has_marks or found.is_noted;
            if (found.at + 1 == html.len) return error.NotPlain;
            switch (html[found.at + 1]) {
                'a'...'z', 'A'...'Z', '/', '!', '?' => break found.at,
                else => from = found.at + 1,
            }
        } else end: {
            has_marks = true;
            break :end html.len;
        };
        return .{ .raw = html[start..self.at], .has_marks = has_marks };
    }

    fn markup(self: *Builder, rest: []const u8) Error!void {
        if (std.mem.startsWith(u8, rest, "!--")) {
            const start = self.at + 4;
            const end = scan.findPos(self.html, start, "-->") orelse return error.NotPlain;
            const body = self.html[start..end];
            if (std.mem.startsWith(u8, self.html[start..], ">") or std.mem.startsWith(u8, self.html[start..], "->") or
                scan.find(body, "--!>") != null) return error.NotPlain;
            self.at = end + 3;
            return self.comment(body);
        }
        if (rest.len > 7 and std.ascii.eqlIgnoreCase(rest[0..8], "!doctype")) {
            const end = scan.findByte(self.html, self.at, '>') orelse return error.NotPlain;
            if (self.mode == .before_html and self.table_closes_paragraph == false) {
                const says = std.mem.trim(u8, self.html[self.at + "<!doctype".len .. end], " \t\r\n");
                self.table_closes_paragraph = if (std.ascii.eqlIgnoreCase(says, "html")) true else null;
            }
            self.at = end + 1;
        } else if (std.mem.startsWith(u8, rest, "![CDATA[") and self.depth > 0 and self.current().in_svg) return error.NotPlain else try self.bogusComment(self.at + 2);
    }

    /// `<?xml …>` and `<![endif]>` count as comments.
    fn bogusComment(self: *Builder, start: usize) Error!void {
        const end = scan.findByte(self.html, start, '>') orelse return error.NotPlain;
        self.at = end + 1;
        try self.comment(self.html[start..end]);
    }

    fn comment(self: *Builder, body: []const u8) Error!void {
        const parent = switch (self.mode) {
            .before_html, .after_html => self.document,
            .after_body => self.root.?,
            else => self.current().node,
        };
        const node = try self.make(lxb.CharacterData);
        node.* = .{ .node = emptyNode(.comment, 0x04), .data = string(try self.newlines(body)) };
        append(parent, &node.node);
    }

    fn current(self: *Builder) *Open {
        return &self.open[self.depth - 1];
    }

    // -- Text ---------------------------------------------------------------

    fn text(self: *Builder) Error!void {
        const run_of = try self.textRun();
        const raw = run_of.raw;
        if (self.mode != .in_body and !(self.mode == .after_body or self.mode == .after_html)) {
            const value = try self.decoded(raw, run_of.has_marks, false);
            const rest = std.mem.trimStart(u8, value, " \t\r\n\x0c");
            if (self.mode != .before_html and self.mode != .before_head)
                try self.addText(self.current().node, value[0 .. value.len - rest.len]);
            if (rest.len == 0) return;
            try self.beginBody();
            return self.addText(self.current().node, rest);
        }
        if (self.mode != .in_body and !isBlank(raw)) self.mode = .in_body;
        switch (self.current().kind.rule) {
            .table, .rows, .row, .colgroup => if (!isBlank(raw)) return error.NotPlain,
            else => if (!self.current().in_svg and self.needsReopening() and !self.isOpen("select")) try self.reopen(),
        }
        try self.addText(self.current().node, try self.decoded(raw, run_of.has_marks, false));
    }

    fn addText(self: *Builder, parent: *Node, value: []const u8) Error!void {
        if (value.len == 0) return;
        self.lookForProgram(value);
        if (try self.addUnread(parent, value)) |node| node.keepWeight(self.weigh(value));
    }

    fn weigh(self: *Builder, value: []const u8) scan.Weight {
        const start = @intFromPtr(value.ptr) -% @intFromPtr(self.html.ptr);
        return if (start < self.html.len) scan.weighIn(self.html, start, start + value.len) else scan.weigh(value);
    }

    fn lookForProgram(self: *Builder, value: []const u8) void {
        if (value.len >= 40 and !self.notes.may_have_programs and scan.findByte(value, 0, '{') != null) self.notes.may_have_programs = true;
    }

    /// The same for the text of a script, which is no program that somebody forgot to mark.
    fn addUnread(self: *Builder, parent: *Node, value: []const u8) Error!?*Node {
        // An end tag that closes nothing does not divide the text around it.
        if (parent.last_child) |last| if (last.type == .text) {
            const before: *lxb.CharacterData = @ptrCast(last);
            before.data = string(try std.mem.concat(self.arena, u8, &.{ before.data.slice(), value }));
            last.keepWeight(scan.weigh(before.data.slice()));
            self.lookForProgram(before.data.slice());
            return null;
        };
        const node = try self.make(lxb.CharacterData);
        node.* = .{ .node = emptyNode(.text, 0x02), .data = string(value) };
        node.node.ns = Node.not_weighed;
        append(parent, &node.node);
        return &node.node;
    }

    fn newlines(self: *Builder, raw: []const u8) Error![]const u8 {
        const first = if (self.has_returns) scan.findByte(raw, 0, '\r') orelse return raw else return raw;
        var out: std.ArrayList(u8) = try .initCapacity(self.arena, raw.len);
        out.appendSliceAssumeCapacity(raw[0..first]);
        for (raw[first..], first..) |c, i| {
            if (c != '\r') out.appendAssumeCapacity(c) else if (i + 1 == raw.len or raw[i + 1] != '\n') out.appendAssumeCapacity('\n');
        }
        return out.items;
    }

    /// `has_marks`: there may be an `&` in it.
    fn decoded(self: *Builder, raw: []const u8, has_marks: bool, in_attribute: bool) Error![]const u8 {
        const value = try self.newlines(raw);
        var mark = if (has_marks) scan.findByte(value, 0, '&') orelse return value else return value;
        // No reference is shorter than the text it stands for.
        var out: std.ArrayList(u8) = try .initCapacity(self.arena, value.len);
        var copied: usize = 0;
        while (true) {
            out.appendSliceAssumeCapacity(value[copied..mark]);
            copied = mark;
            const rest = value[mark + 1 ..];
            if (rest.len > 0 and rest[0] == '#') {
                const is_hex = rest.len > 1 and (rest[1] == 'x' or rest[1] == 'X');
                const from: usize = if (is_hex) 2 else 1;
                var end = from;
                while (end < rest.len and (if (is_hex) std.ascii.isHex(rest[end]) else std.ascii.isDigit(rest[end]))) end += 1;
                if (end == from) {
                    out.appendAssumeCapacity('&');
                    copied = mark + 1;
                } else {
                    const written = std.fmt.parseInt(u21, rest[from..end], if (is_hex) 16 else 10) catch return error.NotPlain;
                    const code = if (written >= 0x80 and written < 0xa0) old_signs[written - 0x80] else written;
                    if (code < 0x20 and code != '\n' and code != '\t' or code >= 0x7f and code < 0xa0) return error.NotPlain;
                    var buffer: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(code, &buffer) catch return error.NotPlain;
                    out.appendSliceAssumeCapacity(buffer[0..len]);
                    copied = mark + 1 + end + @intFromBool(end < rest.len and rest[end] == ';');
                }
            } else {
                var end: usize = 0;
                while (end < rest.len and std.ascii.isAlphanumeric(rest[end])) end += 1;
                if (end < rest.len and rest[end] == ';' and end > 0) {
                    out.appendSliceAssumeCapacity(entities.get(rest[0..end]) orelse return error.NotPlain);
                    copied = mark + 1 + end + 1;
                } else if (oldEntity(rest[0..end])) |name| {
                    // `&copy 2026` has a sign in it, `?a=1&copy=2` has none.
                    if (in_attribute and (name.len < end or end < rest.len and rest[end] == '=')) {
                        out.appendAssumeCapacity('&');
                        copied = mark + 1;
                    } else {
                        out.appendSliceAssumeCapacity(entities.get(name) orelse return error.NotPlain);
                        copied = mark + 1 + name.len;
                    }
                } else {
                    out.appendAssumeCapacity('&');
                    copied = mark + 1;
                }
            }
            mark = scan.findByte(value, copied, '&') orelse break;
        }
        out.appendSliceAssumeCapacity(value[copied..]);
        return out.items;
    }

    // -- Tags ---------------------------------------------------------------

    /// In lower case. `key` is for `names.Table`, null for a name of more than 16 bytes.
    const Name = struct { text: []const u8, end: usize, key: ?u128 };

    fn readName(self: *Builder, from: usize, comptime what: enum { tag, attribute }) Error!Name {
        const html = self.html;
        if (html.len - from >= 16) {
            const Block = @Vector(16, u8);
            const block: Block = html[from..][0..16].*;
            var ends = (block <= @as(Block, @splat(' '))) | (block == @as(Block, @splat('/'))) | (block == @as(Block, @splat('>')));
            if (what == .attribute) ends |= block == @as(Block, @splat('='));
            const found: u16 = @bitCast(ends);
            if (found != 0) {
                const len = @ctz(found);
                const capitals: u16 = @bitCast(block -% @as(Block, @splat('A')) < @as(Block, @splat(26)));
                // Other control characters belong to the name.
                if (capitals & (found ^ (found - 1)) == 0 and bytes[html[from + len]] != .other)
                    return .{ .text = html[from..][0..len], .end = from + len, .key = names.keyIn(block, len) };
            }
        }
        var has_capitals = false;
        const end = for (html[from..], from..) |c, i| switch (bytes[c]) {
            .other => {},
            .capital => has_capitals = true,
            .equals => if (what == .attribute) break i,
            .end => break i,
        } else html.len;
        const text_of = html[from..end];
        const name = if (has_capitals) try std.ascii.allocLowerString(self.arena, text_of) else text_of;
        return .{ .text = name, .end = end, .key = if (name.len <= 16) names.keyOf(name) else null };
    }
    const Byte = enum { other, capital, equals, end };
    const bytes: [256]Byte = table: {
        var of: [256]Byte = @splat(.other);
        for ('A'..'Z' + 1) |c| of[c] = .capital;
        for (" \n\t\r\x0c/>") |c| of[c] = .end;
        of['='] = .equals;
        break :table of;
    };

    const Tag = struct { name: []const u8, kind: Kind, element: *Element, closes_itself: bool };

    fn readTag(self: *Builder) Error!Tag {
        const html = self.html;
        const read = try self.readName(self.at + 1, .tag);
        const name = read.text;
        // Custom elements only have to differ from each other.
        const kind = (if (read.key) |key| kinds.getKey(key, name.len) else null) orelse Kind{ .id = std.hash.Wyhash.hash(0, name) | 1 << 63 };
        const element = try self.make(Element);
        element.* = emptyElement(kind.id);

        const in_svg = kind.rule == .svg or self.depth > 0 and self.current().in_svg;
        var i = read.end;
        while (true) {
            while (i < html.len and isSpace(html[i])) i += 1;
            if (i >= html.len) return error.NotPlain;
            if (html[i] == '>') {
                self.at = i + 1;
                return .{ .name = name, .kind = kind, .element = element, .closes_itself = false };
            }
            if (html[i] == '/') {
                i += 1;
                if (i < html.len and html[i] == '>') {
                    self.at = i + 1;
                    return .{ .name = name, .kind = kind, .element = element, .closes_itself = true };
                }
                continue;
            }
            const start = i;
            const attribute = try self.readName(start, .attribute);
            i = attribute.end;
            if (i == start) return error.NotPlain;
            const id = if (attribute.key) |key| attr_ids.getKey(key, attribute.text.len) else null;
            while (i < html.len and isSpace(html[i])) i += 1;
            var value: []const u8 = "";
            if (i < html.len and html[i] == '=') {
                i += 1;
                while (i < html.len and isSpace(html[i])) i += 1;
                if (i >= html.len) return error.NotPlain;
                const quote = html[i];
                const is_quoted = quote == '"' or quote == '\'';
                const from = i + @intFromBool(is_quoted);
                const end: scan.Found = if (is_quoted) scan.findByteNoting(html, from, quote, '&') orelse return error.NotPlain else unquoted: {
                    var end = from;
                    while (end < html.len and !isSpace(html[end]) and html[end] != '>') end += 1;
                    break :unquoted .{ .at = end, .is_noted = true };
                };
                i = end.at + @intFromBool(is_quoted);
                // Most attributes are for the scripts of the page.
                if (!in_svg and id == null) continue;
                value = try self.decoded(html[from..end.at], end.is_noted, true);
            }
            if (!in_svg) {
                try self.addKnown(element, id orelse continue, attribute.text, value, false);
            } else try self.addAttr(element, attribute.text, value, true);
        }
    }

    fn addAttr(self: *Builder, element: *Element, written: []const u8, value: []const u8, in_svg: bool) Error!void {
        // `href` and `xlink:href` are two attributes with one local name.
        const linked = if (in_svg) std.mem.cutPrefix(u8, written, "xlink:") else null;
        const name = linked orelse written;
        try self.addKnown(element, attr_ids.get(name) orelse return, name, value, linked != null);
    }

    fn addKnown(self: *Builder, element: *Element, id: usize, name: []const u8, value: []const u8, is_linked: bool) Error!void {
        if (id == lxb.attr_id and std.mem.startsWith(u8, value, "S:")) self.notes.may_have_segments = true;
        // The first one of a name counts.
        if (!is_linked and element.mayHave(id)) return;
        element.qualified_name |= Element.markOf(id);
        const attr = try self.make(lxb.PlainAttr);
        attr.* = .{ .id = id, .name = name, .value = value };
        const last: ?*lxb.PlainAttr = @ptrCast(@alignCast(element.last_attr));
        if (last) |before| before.next = attr else element.first_attr = @ptrCast(attr);
        element.last_attr = @ptrCast(attr);
    }

    /// The `<html>` or `<body>` that comes late only adds what the one that is open does not have.
    fn addLate(self: *Builder, node: *Node, tag: Tag) Error!void {
        var at = tag.element.plainAttrs();
        while (at) |a| : (at = a.next) try self.addAttr(@ptrCast(node), a.name, a.value, false);
    }

    fn insert(self: *Builder, tag: Tag) Error!void {
        append(self.current().node, &tag.element.node);
    }

    fn push(self: *Builder, tag: Tag) Error!void {
        if (self.depth > 0) append(self.current().node, &tag.element.node);
        if (self.depth == max_open) return error.NotPlain;
        self.open[self.depth] = .{ .node = &tag.element.node, .name = tag.name, .kind = tag.kind };
        self.depth += 1;
    }

    fn pushImplied(self: *Builder, name: []const u8) Error!void {
        const kind = kinds.get(name).?;
        const element = try self.make(Element);
        element.* = emptyElement(kind.id);
        try self.push(.{ .name = name, .kind = kind, .element = element, .closes_itself = false });
    }

    fn startTag(self: *Builder, comptime skipped: type) Error!void {
        const tag_start = self.at;
        const tag = try self.readTag();
        const rule = tag.kind.rule;
        if (rule == .unsupported) return error.NotPlain;
        // The head is open again for this one.
        var is_late = false;
        defer if (is_late) {
            self.depth = 1;
        };
        sw: switch (self.mode) {
            .before_html => {
                if (rule == .html) try self.push(tag) else try self.pushImplied("html");
                self.root = self.current().node;
                append(self.document, self.root.?);
                self.mode = .before_head;
                if (rule == .html) return;
                continue :sw .before_head;
            },
            .before_head => {
                if (rule == .html) return self.addLate(self.root.?, tag);
                if (rule == .head) try self.push(tag) else try self.pushImplied("head");
                self.head = self.current().node;
                self.mode = .in_head;
                if (rule == .head) return;
                continue :sw .in_head;
            },
            .in_head => {
                if (rule == .html) return self.addLate(self.root.?, tag);
                if (rule == .head) return;
                if (std.mem.eql(u8, tag.name, "noscript")) self.mode = .head_noscript else if (!isOne(tag.name, &head_tags)) {
                    self.depth = 1;
                    self.mode = .after_head;
                    continue :sw .after_head;
                }
            },
            .head_noscript => {
                if (rule == .html) return self.addLate(self.root.?, tag);
                if (rule == .head or std.mem.eql(u8, tag.name, "noscript")) return;
                if (!isOne(tag.name, &.{ "meta", "link", "style" })) {
                    self.depth -= 1;
                    self.mode = .in_head;
                    continue :sw .in_head;
                }
            },
            .after_head => {
                if (rule == .html) return self.addLate(self.root.?, tag);
                if (rule == .head) return;
                if (isOne(tag.name, &head_tags)) {
                    self.open[1] = .{ .node = self.head.?, .name = "head", .kind = kinds.get("head").? };
                    self.depth = 2;
                    is_late = true;
                } else {
                    if (rule == .body) try self.push(tag) else try self.pushImplied("body");
                    self.mode = .in_body;
                    if (rule == .body) return;
                }
            },
            .in_body => {},
            .after_body, .after_html => if (rule != .html) {
                self.mode = .in_body;
            },
        }

        const around = self.current();
        if (around.in_svg) return self.svgTag(tag);
        switch (around.kind.rule) {
            .table, .rows, .row, .colgroup => switch (rule) {
                .caption, .colgroup, .col, .rows, .row, .cell => {},
                .raw => if (around.kind.rule == .colgroup or std.mem.eql(u8, tag.name, "iframe")) return error.NotPlain,
                .template => {},
                else => return error.NotPlain,
            },
            .select, .option, .optgroup => if (self.isOpen("select")) switch (rule) {
                .option, .optgroup => {},
                else => return error.NotPlain,
            },
            else => {},
        }
        switch (rule) {
            .plain, .button, .select, .svg, .island => try self.reopen(),
            .empty => if (!isOne(tag.name, &.{ "base", "link", "meta", "param", "source", "track" })) try self.reopen(),
            else => {},
        }
        switch (rule) {
            .plain => try self.push(tag),
            .ruby_part => {
                if (self.inScope("ruby") != null) self.closeImplied(if (isOne(tag.name, &.{ "rb", "rtc" })) "" else "rtc");
                try self.push(tag);
            },
            .island => {
                try self.push(tag);
                try self.addFormat(.{});
            },
            .block => {
                self.closeParagraph();
                try self.push(tag);
            },
            .paragraph => {
                self.closeParagraph();
                try self.push(tag);
            },
            .heading => {
                self.closeParagraph();
                if (self.current().kind.rule == .heading) self.depth -= 1;
                try self.push(tag);
            },
            .pre => {
                self.closeParagraph();
                try self.push(tag);
                self.skipNewline();
            },
            .form => {
                if (self.form != null) return;
                self.closeParagraph();
                try self.push(tag);
                self.form = self.current().node;
            },
            .item, .definition => {
                var i = self.depth;
                while (i > 0) {
                    i -= 1;
                    const open = self.open[i];
                    if (open.kind.rule == rule) {
                        self.popTo(i);
                        break;
                    }
                    if (open.kind.special and !isOne(open.name, &.{ "address", "div", "p" })) break;
                }
                self.closeParagraph();
                try self.push(tag);
            },
            .formatting => {
                if (std.mem.eql(u8, tag.name, "a")) {
                    if (self.formatNamed("a")) |i| {
                        const element = self.formats[i].element.?;
                        try self.adopt("a");
                        if (self.formatOf(&element.node)) |left| self.removeFormat(left);
                        if (self.openOf(&element.node)) |left| self.removeOpen(left);
                    }
                } else if (std.mem.eql(u8, tag.name, "nobr")) {
                    try self.reopen();
                    if (self.inScope("nobr") != null) try self.adopt("nobr");
                }
                try self.reopen();
                try self.push(tag);
                try self.addFormat(.{ .element = tag.element, .name = tag.name, .kind = tag.kind, .tag = self.html[tag_start..self.at] });
            },
            .button => {
                if (self.isOpen("button")) return error.NotPlain;
                try self.push(tag);
            },
            .select => {
                if (self.isOpen("select")) return error.NotPlain;
                try self.push(tag);
            },
            .option => {
                if (self.current().kind.rule == .option) self.depth -= 1;
                if (!self.isOpen("select")) try self.reopen();
                try self.push(tag);
            },
            .optgroup => {
                if (self.current().kind.rule == .option) self.depth -= 1;
                if (!self.isOpen("select")) try self.reopen() else if (self.current().kind.rule == .optgroup) self.depth -= 1;
                try self.push(tag);
            },
            .empty => try self.insert(tag),
            .rule => {
                self.closeParagraph();
                try self.insert(tag);
            },
            .raw, .rcdata => {
                try self.insert(tag);
                if (tag.closes_itself and std.mem.eql(u8, tag.name, "iframe") and skipped.isUnclosedFrame(self.html[self.at..])) return;
                try self.rawText(tag, tag_start, rule == .rcdata, skipped);
            },
            .table => {
                if (self.paragraph() != null and (self.table_closes_paragraph orelse return error.NotPlain)) self.closeParagraph();
                try self.push(tag);
            },
            .caption, .colgroup, .col, .rows, .row, .cell => try self.tablePart(tag),
            .svg => {
                try self.insert(tag);
                if (tag.closes_itself) return;
                const end = skipped.findSvgEnd(self.html, self.at) orelse return error.NotPlain;
                if (skipped.isDropped(.{ .tag = "", .start = self.at, .end = end, .is_script = false }, self.html)) {
                    self.at = end;
                    self.at = (scan.findByte(self.html, end, '>') orelse return error.NotPlain) + 1;
                    return;
                }
                if (self.depth == max_open) return error.NotPlain;
                self.open[self.depth] = .{ .node = &tag.element.node, .name = tag.name, .kind = tag.kind, .in_svg = true };
                self.depth += 1;
            },
            .template => {
                try self.insert(tag);
                try self.skipTemplate(skipped);
            },
            .body => try self.addLate(self.open[1].node, tag),
            .html => try self.addLate(self.root.?, tag),
            .head => {},
            .unsupported => return error.NotPlain,
        }
    }

    /// What is in a template is no part of the page.
    fn skipTemplate(self: *Builder, comptime skipped: type) Error!void {
        const html = self.html;
        var depth: usize = 1;
        while (scan.findByte(html, self.at, '<')) |lt| {
            self.at = lt;
            const rest = html[lt + 1 ..];
            if (std.mem.startsWith(u8, rest, "!--")) {
                self.at = (scan.findPos(html, lt + 4, "-->") orelse return error.NotPlain) + 3;
            } else if (rest.len > 0 and std.ascii.isAlphabetic(rest[0])) {
                const tag = try self.readTag();
                switch (tag.kind.rule) {
                    .template => depth += 1,
                    .raw, .rcdata => {
                        const close = try std.mem.concat(self.arena, u8, &.{ "</", tag.name });
                        self.at = scan.findIgnoreCasePos(html, self.at, close) orelse return error.NotPlain;
                    },
                    // Its elements with these names hold tags.
                    .svg => if (!tag.closes_itself) {
                        self.at = skipped.findSvgEnd(html, self.at) orelse return error.NotPlain;
                    },
                    .unsupported => return error.NotPlain,
                    else => {},
                }
            } else if (rest.len > 8 and std.ascii.startsWithIgnoreCase(rest, "/template")) {
                self.at = (scan.findByte(html, lt, '>') orelse return error.NotPlain) + 1;
                depth -= 1;
                if (depth == 0) return;
            } else self.at = lt + 1;
        }
        return error.NotPlain;
    }

    fn svgTag(self: *Builder, tag: Tag) Error!void {
        // Text is the same in them, elements are HTML again.
        if (leaves_svg.has(tag.name) or isOne(self.current().name, &.{ "title", "desc" })) return error.NotPlain;
        try self.insert(tag);
        if (tag.closes_itself) return;
        if (self.depth == max_open) return error.NotPlain;
        self.open[self.depth] = .{ .node = &tag.element.node, .name = tag.name, .kind = .{ .id = tag.kind.id }, .in_svg = true };
        self.depth += 1;
    }

    fn skipNewline(self: *Builder) void {
        while (std.mem.startsWith(u8, self.html[self.at..], "</>")) self.at += 3;
        const rest = self.html[self.at..];
        if (std.mem.startsWith(u8, rest, "\r\n")) self.at += 2 else if (rest.len > 0 and (rest[0] == '\n' or rest[0] == '\r')) self.at += 1;
    }

    fn rawText(self: *Builder, tag: Tag, tag_start: usize, has_references: bool, comptime skipped: type) Error!void {
        const html = self.html;
        const start = self.at;
        var has_comment = false;
        const end = while (std.mem.findScalarPos(u8, html, self.at, '<')) |close| : (self.at = close + 1) {
            if (close + 1 == html.len) return error.NotPlain;
            if (html[close + 1] == '!') has_comment = has_comment or std.mem.startsWith(u8, html[close + 2 ..], "--");
            if (html[close + 1] != '/') continue;
            const rest = html[close + 2 ..];
            if (std.ascii.startsWithIgnoreCase(rest, tag.name) and rest.len > tag.name.len and
                (isSpace(rest[tag.name.len]) or rest[tag.name.len] == '/' or rest[tag.name.len] == '>')) break close;
        } else return error.NotPlain;
        var after = end + 2 + tag.name.len;
        while (after < html.len and isSpace(html[after])) after += 1;
        if (after >= html.len or html[after] != '>') return error.NotPlain;
        self.at = after + 1;
        const raw = html[start..end];
        if (raw.len == 0) return;
        if (has_references) {
            const value = try self.decoded(raw, true, false);
            const skips = std.mem.eql(u8, tag.name, "textarea") and (raw[0] == '\n' or raw[0] == '\r');
            return self.addText(&tag.element.node, value[@intFromBool(skips)..]);
        }
        const is_script = std.mem.eql(u8, tag.name, "script");
        if (is_script or std.mem.eql(u8, tag.name, "style")) {
            if (skipped.isDropped(.{ .tag = html[tag_start..start], .start = start, .end = end, .is_script = is_script, .has_comment = has_comment }, html)) return;
            // A script inside a comment inside a script does not end at its end tag.
            if (is_script and has_comment and std.ascii.findIgnoreCase(raw, "<script") != null) return error.NotPlain;
        }
        const value = try self.newlines(raw);
        if (is_script or std.mem.eql(u8, tag.name, "style")) {
            _ = try self.addUnread(&tag.element.node, value);
            return;
        }
        try self.addText(&tag.element.node, value);
    }

    // -- What closes what ---------------------------------------------------

    fn isOpen(self: *Builder, name: []const u8) bool {
        for (self.open[0..self.depth]) |open| if (std.mem.eql(u8, open.name, name)) return true;
        return false;
    }

    /// Close the elements from `index` inwards.
    fn popTo(self: *Builder, index: usize) void {
        self.depth = index;
    }

    /// Close a cell or something else that had `addFormat(.{})` at its start.
    fn popIsland(self: *Builder, index: usize) void {
        self.depth = index;
        while (self.formats_len > 0) {
            self.formats_len -= 1;
            if (self.formats[self.formats_len].element == null) return;
        }
    }

    fn bounds(rule: Rule) bool {
        return switch (rule) {
            .html, .table, .caption, .cell, .select, .island => true,
            else => false,
        };
    }

    fn inScope(self: *Builder, name: []const u8) ?usize {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.open[i].name, name)) return i;
            if (bounds(self.open[i].kind.rule)) return null;
        }
        return null;
    }

    /// Close what needs no end tag of its own.
    fn closeImplied(self: *Builder, except: []const u8) void {
        while (true) {
            const name = self.current().name;
            if (!isOne(name, &.{ "dd", "dt", "li", "optgroup", "option", "p", "rb", "rp", "rt", "rtc" }) or std.mem.eql(u8, name, except)) return;
            self.depth -= 1;
        }
    }

    // -- Formatting ---------------------------------------------------------

    fn openOf(self: *Builder, node: *Node) ?usize {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            if (self.open[i].node == node) return i;
        }
        return null;
    }

    fn removeOpen(self: *Builder, index: usize) void {
        std.mem.copyForwards(Open, self.open[index .. self.depth - 1], self.open[index + 1 .. self.depth]);
        self.depth -= 1;
    }

    fn formatOf(self: *Builder, node: *Node) ?usize {
        for (self.formats[0..self.formats_len], 0..) |format, i| if (format.element) |e| if (&e.node == node) return i;
        return null;
    }

    /// The last one of this name after the last border.
    fn formatNamed(self: *Builder, name: []const u8) ?usize {
        var i = self.formats_len;
        while (i > 0) {
            i -= 1;
            if (self.formats[i].element == null) return null;
            if (std.mem.eql(u8, self.formats[i].name, name)) return i;
        }
        return null;
    }

    fn removeFormat(self: *Builder, index: usize) void {
        std.mem.copyForwards(Format, self.formats[index .. self.formats_len - 1], self.formats[index + 1 .. self.formats_len]);
        self.formats_len -= 1;
    }

    fn addFormat(self: *Builder, format: Format) Error!void {
        if (format.element != null) {
            // Of four equal ones the first is forgotten.
            var equal: usize = 0;
            var first: usize = 0;
            var i = self.formats_len;
            while (i > 0) {
                i -= 1;
                if (self.formats[i].element == null) break;
                if (!std.mem.eql(u8, self.formats[i].tag, format.tag)) continue;
                equal += 1;
                first = i;
            }
            if (equal >= 3) self.removeFormat(first);
        }
        if (self.formats_len == max_formats) return error.NotPlain;
        self.formats[self.formats_len] = format;
        self.formats_len += 1;
    }

    fn needsReopening(self: *Builder) bool {
        if (self.formats_len == 0) return false;
        const last = self.formats[self.formats_len - 1].element orelse return false;
        return self.openOf(&last.node) == null;
    }

    /// Open the formatting elements again that a block has closed.
    fn reopen(self: *Builder) Error!void {
        if (!self.needsReopening()) return;
        var from = self.formats_len - 1;
        while (from > 0) : (from -= 1) {
            const before = self.formats[from - 1].element orelse break;
            if (self.openOf(&before.node) != null) break;
        }
        for (self.formats[from..self.formats_len]) |*format| {
            const copy = try self.copyOf(format.element.?);
            try self.push(.{ .name = format.name, .kind = format.kind, .element = copy, .closes_itself = false });
            format.element = copy;
        }
    }

    fn copyOf(self: *Builder, element: *Element) Error!*Element {
        const copy = try self.make(Element);
        copy.* = std.mem.zeroes(Element);
        copy.node = emptyNode(.element, element.node.local_name);
        var at = element.plainAttrs();
        while (at) |a| : (at = a.next) try self.addAttr(copy, a.name, a.value, false);
        return copy;
    }

    /// The end tag of a formatting element (in the standard, the adoption agency algorithm): `<b><p>x</b>y`
    /// is a `b` before the paragraph and another one inside.
    fn adopt(self: *Builder, name: []const u8) Error!void {
        if (std.mem.eql(u8, self.current().name, name) and self.formatOf(self.current().node) == null) {
            self.depth -= 1;
            return;
        }
        for (0..8) |_| {
            const listed = self.formatNamed(name) orelse return self.closeInline(name);
            const element = self.formats[listed].element.?;
            const at = self.openOf(&element.node) orelse return self.removeFormat(listed);
            for (self.open[at + 1 .. self.depth]) |open| if (bounds(open.kind.rule)) return;
            var block_at = for (self.open[at + 1 .. self.depth], at + 1..) |open, i| {
                if (open.kind.special) break i;
            } else {
                self.depth = at;
                return self.removeFormat(listed);
            };
            const block = self.open[block_at].node;
            const ancestor = self.open[at - 1];
            switch (ancestor.kind.rule) {
                .table, .rows, .row => return error.NotPlain,
                else => {},
            }
            // Where the copy of the element goes in the list.
            var place = listed;
            var last = block;
            var i = block_at - 1;
            var steps: usize = 1;
            while (i > at) : ({
                i -= 1;
                steps += 1;
            }) {
                var known_at = self.formatOf(self.open[i].node);
                if (known_at) |k| if (steps > 3) {
                    self.removeFormat(k);
                    if (k < place) place -= 1;
                    known_at = null;
                };
                const k = known_at orelse {
                    self.removeOpen(i);
                    block_at -= 1;
                    continue;
                };
                const copy = try self.copyOf(self.formats[k].element.?);
                self.formats[k].element = copy;
                self.open[i].node = &copy.node;
                if (last == block) place = k + 1;
                move(&copy.node, last);
                last = &copy.node;
            }
            move(ancestor.node, last);

            const copy = try self.copyOf(element);
            while (block.first_child) |child| move(&copy.node, child);
            append(block, &copy.node);
            const old = self.formatOf(&element.node).?;
            var format = self.formats[old];
            format.element = copy;
            self.removeFormat(old);
            if (old < place) place -= 1;
            std.mem.copyBackwards(Format, self.formats[place + 1 .. self.formats_len + 1], self.formats[place..self.formats_len]);
            self.formats[place] = format;
            self.formats_len += 1;
            // It takes the place after the block.
            const kind = self.open[at].kind;
            const written = self.open[at].name;
            self.removeOpen(at);
            std.mem.copyBackwards(Open, self.open[block_at + 1 .. self.depth + 1], self.open[block_at..self.depth]);
            self.open[block_at] = .{ .node = &copy.node, .name = written, .kind = kind };
            self.depth += 1;
        }
    }

    fn paragraph(self: *Builder) ?usize {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            const rule = self.open[i].kind.rule;
            if (rule == .paragraph) return i;
            if (rule == .button or bounds(rule)) return null;
        }
        return null;
    }

    fn closeParagraph(self: *Builder) void {
        if (self.paragraph()) |i| self.popTo(i);
    }

    fn tablePart(self: *Builder, tag: Tag) Error!void {
        const rule = tag.kind.rule;
        // Leave the cell; what is open in it closes with it.
        switch (self.current().kind.rule) {
            .table, .rows, .row, .colgroup => {},
            else => self.popIsland(self.openCell() orelse return if (self.isOpen("table")) error.NotPlain else {}),
        }
        if (self.current().kind.rule == .colgroup) {
            if (rule == .col) return self.insert(tag);
            self.depth -= 1;
        }
        if (rule != .cell and self.current().kind.rule == .row) self.depth -= 1;
        if (rule != .cell and rule != .row and self.current().kind.rule == .rows) self.depth -= 1;
        const around = self.current().kind.rule;
        switch (rule) {
            .caption, .colgroup, .rows => if (around != .table) return error.NotPlain,
            .row => if (around == .table) try self.pushImplied("tbody"),
            .cell => {
                if (around == .table) try self.pushImplied("tbody");
                if (self.current().kind.rule == .rows) try self.pushImplied("tr");
            },
            else => return error.NotPlain,
        }
        try self.push(tag);
        if (rule == .cell or rule == .caption) try self.addFormat(.{});
    }

    fn openCell(self: *Builder) ?usize {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            switch (self.open[i].kind.rule) {
                .cell => return i,
                .table, .html, .caption => return null,
                else => {},
            }
        }
        return null;
    }

    fn endTag(self: *Builder) Error!void {
        const html = self.html;
        const start = self.at + 2;
        if (start >= html.len) return error.NotPlain;
        if (html[start] == '>') {
            self.at = start + 1;
            return;
        }
        if (!std.ascii.isAlphabetic(html[start])) return self.bogusComment(start);
        const read = try self.readName(start, .tag);
        const name = read.text;
        const gt = if (read.end < html.len and html[read.end] == '>') read.end else scan.findByte(html, read.end, '>') orelse return error.NotPlain;
        if (std.mem.findAny(u8, html[read.end..gt], "\"'") != null) return error.NotPlain;
        self.at = gt + 1;
        const kind = (if (read.key) |key| kinds.getKey(key, name.len) else null) orelse Kind{ .id = 0 };
        const rule = kind.rule;
        if (rule == .unsupported) return error.NotPlain;
        const is_break = std.mem.eql(u8, name, "br");
        const needs_body = rule == .body or rule == .html or is_break;

        switch (self.mode) {
            .before_html, .before_head => return if (needs_body or rule == .head) error.NotPlain,
            .in_head => {
                if (rule == .head) {
                    self.depth -= 1;
                    self.mode = .after_head;
                }
                if (!needs_body) return;
                try self.beginBody();
            },
            .head_noscript => {
                if (is_break) return error.NotPlain;
                if (!std.mem.eql(u8, name, "noscript")) return;
                self.depth -= 1;
                self.mode = .in_head;
                return;
            },
            .after_head => {
                if (!needs_body) return;
                try self.beginBody();
            },
            .in_body, .after_body, .after_html => {},
        }
        if (self.current().kind.rule == .colgroup and rule != .colgroup and rule != .col) self.depth -= 1;
        if (rule == .body or rule == .html) {
            for (self.open[1..self.depth]) |open| {
                if (open.in_svg) return error.NotPlain;
                if (bounds(open.kind.rule)) return;
            }
            self.mode = if (rule == .body) .after_body else .after_html;
            return;
        }
        self.mode = .in_body;
        if (self.current().in_svg) {
            var i = self.depth - 1;
            while (self.open[i].in_svg) : (i -= 1) if (std.mem.eql(u8, self.open[i].name, name)) return self.popTo(i);
            switch (rule) {
                .block, .plain => {},
                else => return error.NotPlain,
            }
        }
        const around = self.current();
        switch (around.kind.rule) {
            .table, .rows, .row => switch (rule) {
                .cell, .caption, .colgroup, .col => return,
                .paragraph => return error.NotPlain,
                else => if (is_break) return error.NotPlain,
            },
            .select, .option, .optgroup => if (self.isOpen("select")) switch (rule) {
                .select, .option, .optgroup => {},
                else => return error.NotPlain,
            },
            else => {},
        }
        switch (rule) {
            .formatting => return self.adopt(name),
            .plain, .option, .optgroup, .ruby_part => return self.closeInline(name),
            .island => if (self.inScope(name)) |at| self.popIsland(at),
            .paragraph => {
                // Alone it makes an empty one.
                if (self.paragraph() == null) try self.pushImplied("p");
                return self.popTo(self.paragraph().?);
            },
            .heading => {
                var at = self.depth;
                while (at > 0) {
                    at -= 1;
                    if (self.open[at].kind.rule == .heading) return self.popTo(at);
                    if (bounds(self.open[at].kind.rule)) return;
                }
            },
            .form => {
                const form = self.form orelse return;
                self.form = null;
                const at = self.openOf(form) orelse return;
                for (self.open[at..self.depth]) |open| if (bounds(open.kind.rule)) return;
                self.closeImplied("");
                // What is open inside stays open.
                self.removeOpen(at);
            },
            .table, .rows, .row => {
                if (self.isInnermost(.table, name)) return;
                while (true) {
                    const inner = self.current().*;
                    switch (inner.kind.rule) {
                        .table, .rows, .row, .colgroup => {
                            self.depth -= 1;
                            if (std.mem.eql(u8, inner.name, name)) return;
                            if (inner.kind.rule == .table) return error.NotPlain;
                        },
                        else => self.popIsland(self.openCell() orelse return error.NotPlain),
                    }
                }
            },
            .cell => {
                const cell = self.openCell() orelse return;
                if (std.mem.eql(u8, self.open[cell].name, name)) self.popIsland(cell);
            },
            .colgroup => {
                if (around.kind.rule == .colgroup) self.depth -= 1;
            },
            .caption => {
                var at = self.depth;
                while (at > 0) {
                    at -= 1;
                    switch (self.open[at].kind.rule) {
                        .caption => return self.popIsland(at),
                        .table, .html => return,
                        else => {},
                    }
                }
            },
            .block, .pre, .item, .definition, .button, .select => {
                var at = self.depth;
                while (at > 0) {
                    at -= 1;
                    const open = self.open[at];
                    if (std.mem.eql(u8, open.name, name)) return self.popTo(at);
                    if (bounds(open.kind.rule)) return;
                    if (rule == .item and isOne(open.name, &.{ "ol", "ul" })) return;
                }
            },
            // They are never open.
            .empty, .rule, .raw, .rcdata, .head, .template, .col, .svg => if (is_break) {
                try self.reopen();
                try self.pushImplied("br");
                self.depth -= 1;
            },
            .html, .body, .unsupported => return error.NotPlain,
        }
    }

    /// Whether the innermost table has no open part of this name.
    fn isInnermost(self: *Builder, rule: Rule, name: []const u8) bool {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.open[i].name, name)) return false;
            if (self.open[i].kind.rule == rule) return true;
        }
        return true;
    }

    fn closeInline(self: *Builder, name: []const u8) Error!void {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.open[i].name, name)) return self.popTo(i);
            if (self.open[i].kind.special) return;
        }
    }
};

fn isOne(name: []const u8, others: []const []const u8) bool {
    for (others) |other| if (std.mem.eql(u8, name, other)) return true;
    return false;
}

fn string(value: []const u8) lxb.Str {
    return .{ .data = @constCast(value.ptr), .length = value.len };
}

/// Take a node from its place to the end of `parent`.
fn move(parent: *Node, node: *Node) void {
    if (node.parent) |old| {
        if (node.prev) |prev| prev.next = node.next else old.first_child = node.next;
        if (node.next) |next| next.prev = node.prev else old.last_child = node.prev;
        node.next = null;
    }
    append(parent, node);
}

fn append(parent: *Node, node: *Node) void {
    node.parent = parent;
    node.prev = parent.last_child;
    if (parent.last_child) |last| last.next = node else parent.first_child = node;
    parent.last_child = node;
}
