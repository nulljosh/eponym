#!/bin/sh
# ponytail: compose the Pages site. The web app is the root, the marketing page is /about,
# and /app stays alive as a redirect for old links.
set -e
cd "$(dirname "$0")/.."
# The i18n bundles are generated; a stale one ships strings that no longer match the catalog.
python3 scripts/gen-i18n.py --check
rm -rf dist && mkdir -p dist/about dist/app
cp -R web/. dist/
mkdir -p dist/fonts && cp fonts/*.woff2 fonts/OFL.txt dist/fonts/
cp -R landing/. dist/about/
cp landing/robots.txt landing/sitemap.xml landing/og.png dist/
printf '<!doctype html><meta charset="utf-8"><title>Eponym</title><link rel="canonical" href="/"><meta http-equiv="refresh" content="0;url=/">' > dist/app/index.html
# Stamp the scripts with a content hash so a browser never pairs new HTML with an old bundle.
# shasum and sed -i.bak work on both macOS and Linux, where the site is put live from.
V=$(cat web/i18n.js web/webmcp.js | shasum | cut -c1-8)
sed -i.bak "s#src=\"i18n.js\"#src=\"i18n.js?v=$V\"#; s#src=\"webmcp.js\"#src=\"webmcp.js?v=$V\"#" dist/index.html
VL=$(shasum landing/i18n.js | cut -c1-8)
sed -i.bak "s#src=\"i18n.js\"#src=\"i18n.js?v=$VL\"#" dist/about/index.html
rm -rf dist/.vercel dist/.wrangler dist/.env.local dist/index.html.bak dist/about/index.html.bak
echo "built dist/ (app at /, about at /about)"
