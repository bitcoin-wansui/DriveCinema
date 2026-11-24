// swift-tools-version:5.7
// The swift-tools-version declares the minimum version of Swift required to build this package.

// Copyright 2021 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import PackageDescription

let googleSignInVersion = "10.0.0"

let package = Package(
  name: "GoogleSignIn",
  defaultLocalization: "en",
  platforms: [
    .macOS(.v12),
    .iOS(.v15)
  ],
  products: [
    .library(
      name: "GoogleSignIn",
      targets: [
        "GoogleSignIn",
      ]
    ),
    .library(
      name: "GoogleSignInSwift",
      targets: [
        "GoogleSignInSwift",
      ]
    ),
  ],
  dependencies: [
    .package(name: "AppAuth", path: "../AppAuth-iOS"),
    .package(name: "AppCheck", path: "../app-check"),
    .package(name: "GTMAppAuth", path: "../GTMAppAuth"),
    .package(name: "GTMSessionFetcher", path: "../gtm-session-fetcher"),
    
    .package(name: "GoogleUtilities", path: "../GoogleUtilities"),
  ],
  targets: [
    .target(
      name: "GoogleSignIn",
      dependencies: [
        .product(name: "AppAuth", package: "AppAuth"),
        .product(name: "AppAuthCore", package: "AppAuth"),
        .product(name: "AppCheckCore", package: "AppCheck"),
        .product(name: "GTMAppAuth", package: "GTMAppAuth"),
        .product(name: "GTMSessionFetcherCore", package: "GTMSessionFetcher"),
      ],
      path: "GoogleSignIn/Sources",
      resources: [
        .process("Resources"),
        .process("Strings"),
      ],
      publicHeadersPath: "Public",
      cSettings: [
        .headerSearchPath("../../"),
        .define("GID_SDK_VERSION", to: googleSignInVersion),
      ],
      linkerSettings: [
        .linkedFramework("CoreGraphics"),
        .linkedFramework("CoreText"),
        .linkedFramework("Foundation"),
        .linkedFramework("LocalAuthentication"),
        .linkedFramework("Security"),
        .linkedFramework("AppKit", .when(platforms: [.macOS])),
        .linkedFramework("UIKit", .when(platforms: [.iOS])),
      ]
    ),
    .target(
      name: "GoogleSignInSwift",
      dependencies: [
        "GoogleSignIn",
      ],
      path: "GoogleSignInSwift/Sources",
      resources: [
        .copy("Resources/PrivacyInfo.xcprivacy")
      ]
    ),
    
    
  ]
)
