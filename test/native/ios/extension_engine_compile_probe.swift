// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
//
// SPDX-License-Identifier: MPL-2.0

import Flutter

// Compile audit only; not linked into the production extension. This does not
// prove engine execution, AOT assets, SQLite or memory feasibility.
func compileExtensionEngineAPI() -> FlutterEngine {
  let engine = FlutterEngine(
    name: "peerlink.nse.probe",
    project: nil,
    allowHeadlessExecution: true
  )
  _ = engine.run(withEntrypoint: "peerlinkNseProbe")
  engine.destroyContext()
  return engine
}
