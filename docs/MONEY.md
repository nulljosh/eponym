# Eponym Money

How Eponym makes money. The company plan is `REVENUE.md` in the Code root; the ledger is `GTM.md`.

## Price and rail

Free to download (ASC 6794988021), iPhone, iPad and Mac. From 2.2.0, Eponym Pro is $1.99 a month or $14.99 a year after 3 free days, sold through the App Store. Apple keeps 15%. The web app stays free and has no Pro.

## What is actually sold

Word families (every word grown from the same root) and more than 10 saved words. Looking words up, the full origin, pronunciation, the widget and offline copies of past lookups stay free. The word data comes from Wiktionary under CC BY-SA, so Pro sells the app's work, never the data, and the credit stays on every word.

Anyone who had Eponym before 2.2.0, paid or free, keeps everything (`ProPlan.hadItBefore`).

## Who pays and why

A word lover or writer who follows a root from word to word and keeps long lists of favourites.

## Cost to serve

No paid API found in the app or the pipeline. The pipeline is Python with only the standard library, reading Wiktionary. The REST and MCP functions run on Cloudflare. Hosting is Cloudflare, with no paid service behind it.

## Where we are

- 2026-10-28: renamed from Wordroot to Eponym. The Pages project, host and bundle ID keep the old name on purpose.
- 2026-11-01: version 2.0.1 was submitted. The store listing says Eponym from that version.
- Revenue: no verified number (the App Store Connect key cannot read sales yet).

## Role in the company plan

Catalogue. GTM.md lists it. Under Stage 2 it either earns a place on the grid or is retired.

## Next

Ship 2.2.0, then read the first month of trials.

## Million, billion, trillion

**A million.** Eponym is the dictionary a million word lovers keep on their phone.

**A billion.** Eponym is the word reference on every Jaybulb device, the tool people open first when a word puzzles them.

**A trillion.** Eponym is the etymology layer under every reading app on the platform, and the Wiktionary credit travels with it.

## Change it

Plan prices live in App Store Connect and in `ios/UITests/Eponym.storekit`. Only with Joshua's yes in chat.

Anyone who got Eponym before 2.2.0 keeps everything in it.

*ASC 6794988021. Verified 2026-11-02.*
