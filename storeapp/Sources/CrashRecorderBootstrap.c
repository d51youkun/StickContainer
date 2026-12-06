//
//  CrashRecorderBootstrap.c
//  StickContainer — early crash-recorder install (9.6.3)
//
//  A constructor that runs at image load — before main(),
//  before any Swift in the image — and hands over to the
//  Swift side (CrashRecorder.bootstrap) to install the
//  crash handlers and write the launch-start marker.
//
//  This file is compiled into BOTH:
//    - the store app (StoreApp target: every file under
//      storeapp/Sources is part of the target), and
//    - the host (CI copies it into
//      LiveContainerSwiftUI/Utilities next to the shared
//      account sources, so it lands in the host's SwiftUI
//      framework, which the host app loads at process
//      start).
//  For the store guest the StoreApp image loads when the
//  guest is launched (or dlopen'd for host recovery), so
//  its constructor marks the store's launch start.
//
//  Why a constructor at all: the failure under diagnosis
//  (9.6.2) is a launch that produces no system crash log.
//  If the reinstalled bundle is rejected by code-signature
//  validation, dyld refuses to load the image and this
//  constructor never runs — the ABSENCE of a launch-start
//  marker after a signing snapshot is itself the evidence.
//  If the image loads, the marker and the handlers are in
//  place before any launch code can crash.
//

#include <stddef.h>

extern void ACPCrashRecorderBootstrap(void);

__attribute__((constructor))
static void ACPCrashRecorderInstall(void) {
    ACPCrashRecorderBootstrap();
}
