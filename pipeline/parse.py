#!/usr/bin/env python3
"""Read words from the Wiktionary API or a full dump, extract etymology chains, write eponym.sqlite.

By default the sample words are fetched one at a time from the API. With `--dump`, every entry
in the chosen language is read from a downloaded enwiktionary pages-articles XML dump instead.
ponytail: regex over wikitext; only the first Etymology section of an entry is read.

Words are looked up in a chosen language (`--lang`, default English). The English Wiktionary
carries entries for thousands of languages under one consistent set of etymology templates,
so the language selects which `==Section==` of a page to read rather than which site to fetch.
"""
import argparse
import bz2
import json
import re
import sqlite3
import sys
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "i18n" / "strings.json"
DB = Path(__file__).parent / "eponym.sqlite"
API = "https://en.wiktionary.org/w/api.php?action=parse&prop=wikitext&format=json&page={}"

# etymology templates: {{inh|en|enm|water}}, {{der|...}}, {{bor|...}}, {{cog|...}}
LINK_RE = re.compile(r"\{\{(inh\+?|der\+?|bor\+?)\|[^|}]*\|([^|}]+)\|([^|}]*)")
# {{cog|de|Wasser}} has no current-language param — lang is param 1, form param 2
COG_RE = re.compile(r"\{\{(cog)\|([^|}]+)\|([^|}]*)")
# {{root|en|ine-pro|*wed-}} — lang is param 2, root form param 3
ROOT_RE = re.compile(r"\{\{root\|[^|]*\|([^|}]+)\|([^|}]+)")

REL = {"inh": "inherited", "der": "derived", "bor": "borrowed", "cog": "cognate"}


def catalog():
    """Language metadata and the sample word lists, shared with the web and Apple apps."""
    with open(CATALOG, encoding="utf-8") as f:
        return json.load(f)


def word_languages():
    """code -> ==Section== heading that language uses on the English Wiktionary."""
    return {w["code"]: w["section"] for w in catalog()["wordLanguages"]}


def sample_words(lang):
    """The word-of-the-day list for `lang` — the same words the apps rotate through."""
    return catalog()["wordsOfTheDay"].get(lang, [])


def fetch_wikitext(word):
    url = API.format(urllib.parse.quote(word))
    req = urllib.request.Request(url, headers={"User-Agent": "eponym-app/0.1 (info@jaybulb.com)"})
    with urllib.request.urlopen(req, timeout=30) as r:
        data = json.load(r)
    return data.get("parse", {}).get("wikitext", {}).get("*", "")


def language_section(wikitext, name):
    """Body of the ``==Name==`` section, or "". Stops at the next level-2 heading.

    Without this, a word spelled the same in several languages ("chat") yields whichever
    etymology happens to appear first on the page — often somebody else's.
    """
    m = re.search(rf"^==\s*{re.escape(name)}\s*==\s*$", wikitext, re.M)
    if not m:
        return ""
    after = wikitext[m.end():]
    end = re.search(r"^==[^=]", after, re.M)
    return after[: end.start()] if end else after


def etymology_section(wikitext, section="English"):
    body = language_section(wikitext, section)
    m = re.search(r"===\s*Etymology[^=]*===\n(.*?)(?=\n==|\Z)", body, re.S)
    return m.group(1) if m else ""


def edges(ety):
    """(ancestor, ancestor_lang, relation) for every etymology template in a section."""
    out = []
    for kind, lang, ancestor in LINK_RE.findall(ety) + COG_RE.findall(ety):
        if ancestor.strip() not in ("", "-"):  # "-" names the language without a term
            out.append((ancestor.strip(), lang.strip(), REL[kind.rstrip("+")]))
    for lang, form in ROOT_RE.findall(ety):
        out.append((form.strip(), lang.strip(), "root"))
    return out


def dump_pages(path):
    """(title, wikitext) for each main-namespace page of an XML dump, .bz2 or plain.

    Streams: the full dump is far too large to hold in memory.
    """
    opener = bz2.open if str(path).endswith(".bz2") else open
    with opener(path, "rb") as f:
        context = ET.iterparse(f, events=("start", "end"))
        _, root = next(context)
        page = {}
        for event, el in context:
            if event != "end":
                continue
            tag = el.tag.rsplit("}", 1)[-1]  # drop the MediaWiki export namespace
            if tag in ("title", "ns", "text"):
                page[tag] = el.text or ""
            elif tag == "page":
                if page.get("ns") == "0":
                    yield page.get("title", ""), page.get("text", "")
                page = {}
                root.clear()


def main(argv=None):
    langs = word_languages()
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--lang", default="en", choices=sorted(langs),
                    help="language of the words to parse (default: en)")
    ap.add_argument("--words", nargs="+", help="override the sample word list")
    ap.add_argument("--dump", type=Path,
                    help="parse an enwiktionary pages-articles dump (.xml or .xml.bz2); "
                         "every word in --lang unless --words is given")
    args = ap.parse_args(argv)

    words = args.words or ([] if args.dump else sample_words(args.lang))
    if not words and not args.dump:
        sys.exit(f"no sample words for {args.lang!r}; pass --words explicitly")
    section = langs[args.lang]

    con = sqlite3.connect(DB)
    con.executescript(
        """
        CREATE TABLE IF NOT EXISTS words (word TEXT, lang TEXT, etymology TEXT, PRIMARY KEY (word, lang));
        CREATE TABLE IF NOT EXISTS edges (word TEXT, lang TEXT, ancestor TEXT, ancestor_lang TEXT, relation TEXT);
        """
    )
    # Only this language's rows are rebuilt, so parsing German after English adds to the
    # graph instead of replacing it.
    con.execute("DELETE FROM words WHERE lang=?", (args.lang,))
    con.execute("DELETE FROM edges WHERE lang=?", (args.lang,))

    if args.dump:
        wanted = set(words)
        pages = (
            (title, text) for title, text in dump_pages(args.dump)
            if (not wanted or title in wanted) and language_section(text, section)
        )
    else:
        pages = ((word, fetch_wikitext(word)) for word in words)

    total = 0
    for word, wikitext in pages:
        ety = etymology_section(wikitext, section)
        found = edges(ety)
        con.execute("INSERT OR REPLACE INTO words VALUES (?,?,?)", (word, args.lang, ety.strip()))
        con.executemany(
            "INSERT INTO edges VALUES (?,?,?,?,?)",
            [(word, args.lang, *edge) for edge in found],
        )
        total += 1
        if not args.dump:
            print(f"{word}: {len(found)} edges")
    if args.dump:
        print(f"{total} words")
    con.commit()
    con.close()
    print(f"wrote {DB} ({args.lang})")


if __name__ == "__main__":
    main()
