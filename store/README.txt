apps/        unencrypted .ipa files to offer; Name.txt beside Name.ipa is its description
sources.txt  AltStore-style source addresses (https), one per line
In the virtual iPhone open http://192.168.64.1:8104 in Safari, then Share > Add to Home Screen (it is called V Store).

appstore.py  search and download from the App Store under your own Apple ID, on the Mac only:
             ipatool auth login   (once, in Terminal), then   python3 -I store/appstore.py
             Files land in downloads/ encrypted; the virtual iPhone's store does not offer them.

The virtual iPhone's store page has the same App Store search and download (10 downloads per bridge run).
backup.txt   one line, a folder on the Mac: every finished download is also copied there.
