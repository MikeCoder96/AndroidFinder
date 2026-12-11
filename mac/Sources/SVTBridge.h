// Bridging header: exposes the SVT-AV1 encoder C API (Homebrew `svt-av1`) to Swift.
// build.sh passes it with -import-objc-header and bundles libSvtAv1Enc into the app.
#include <svt-av1/EbSvtAv1Enc.h>
