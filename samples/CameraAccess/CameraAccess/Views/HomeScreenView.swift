/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

//
// HomeScreenView.swift
//
// Welcome screen that guides users through the DAT SDK registration process.
// This view is displayed when the app is not yet registered.
//

import MWDATCore
import SwiftUI

struct HomeScreenView: View {
  @ObservedObject var viewModel: WearablesViewModel
  @ObservedObject private var glasses = CustomGlassesManager.shared
  @State private var showSettings = false
  @State private var showGlassesScan = false

  var body: some View {
    ZStack {
      Color.white.edgesIgnoringSafeArea(.all)

      VStack(spacing: 12) {
        HStack {
          // Glasses Status Badge if connected
          if glasses.state == .connected {
            HStack(spacing: 6) {
              Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
              Text(glasses.connectedDeviceName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.black)
              if glasses.batteryLevel >= 0 {
                Text("• \(glasses.batteryLevel)%")
                  .font(.system(size: 12, design: .monospaced))
                  .foregroundColor(.gray)
              }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.green.opacity(0.12))
            .cornerRadius(16)
          }

          Spacer()

          Button {
            showSettings = true
          } label: {
            Image(systemName: "gearshape")
              .resizable()
              .aspectRatio(contentMode: .fit)
              .foregroundColor(.black)
              .frame(width: 24, height: 24)
          }
        }

        Spacer()

        Image(.cameraAccessIcon)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .frame(width: 120)

        VStack(spacing: 12) {
          HomeTipItemView(
            resource: .smartGlassesIcon,
            title: "Video & AI Capture",
            text: "Stream video and detect any object in real-time using NVIDIA Locate Anything on Thor GPU."
          )
          HomeTipItemView(
            resource: .soundIcon,
            title: "Open-Ear Audio & EDITH AI",
            text: "Hear tactical scene reasoning and hands-free voice responses powered by EDITH."
          )
          HomeTipItemView(
            resource: .walkingIcon,
            title: "Enjoy On-the-Go",
            text: "Stay hands-free with smart glasses, or test anytime using iPhone camera."
          )
        }

        Spacer()

        VStack(spacing: 14) {
          Text(glasses.state == .connected ?
               "Connected to \(glasses.connectedDeviceName). Ready to stream to Thor Vision & EDITH." :
               "Connect your smart glasses directly via Bluetooth to stream to Thor Vision & EDITH.")
            .font(.system(size: 14))
            .foregroundColor(.gray)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)

          if glasses.state == .connected {
            CustomButton(
              title: "Enter Vision Stream (Glasses Paired)",
              style: .primary,
              isDisabled: false
            ) {
              viewModel.skipToIPhoneMode = true
            }

            CustomButton(
              title: "Manage Glasses Connection",
              style: .secondary,
              isDisabled: false
            ) {
              showGlassesScan = true
            }
          } else {
            CustomButton(
              title: "Pair Smart Glasses (Bluetooth)",
              style: .primary,
              isDisabled: false
            ) {
              showGlassesScan = true
            }

            CustomButton(
              title: "Start on iPhone (Camera)",
              style: .secondary,
              isDisabled: false
            ) {
              viewModel.skipToIPhoneMode = true
            }
          }
        }
      }
      .padding(.all, 24)
    }
    .sheet(isPresented: $showGlassesScan) {
      GlassesScanSheetView()
    }
    .sheet(isPresented: $showSettings) {
      SettingsView()
    }
    .onAppear {
      glasses.syncExistingConnection()
    }
  }

}

struct HomeTipItemView: View {
  let resource: ImageResource
  let title: String
  let text: String

  var body: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(resource)
        .resizable()
        .renderingMode(.template)
        .foregroundColor(.black)
        .aspectRatio(contentMode: .fit)
        .frame(width: 24)
        .padding(.leading, 4)
        .padding(.top, 4)

      VStack(alignment: .leading, spacing: 6) {
        Text(title)
          .font(.system(size: 18, weight: .semibold))
          .foregroundColor(.black)

        Text(text)
          .font(.system(size: 15))
          .foregroundColor(.gray)
      }
      Spacer()
    }
  }
}
