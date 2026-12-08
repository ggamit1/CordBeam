#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/tests
xcrun swiftc -swift-version 6 -module-cache-path .build/tests/ModuleCache \
    Sources/PhoneTypes.swift Sources/FileTransfer.swift Sources/PhoneBrowser.swift Sources/PhoneFileTable.swift Sources/ImageThumbnails.swift Sources/TransferHistory.swift Sources/GlassFolderIcon.swift Tests/TransferChecks.swift \
    -o .build/tests/TransferChecks
.build/tests/TransferChecks
