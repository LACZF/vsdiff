#!/bin/sh
#  TwinDiff, a visual diff tool for HarmonyOS.
#
#  Build the TwinDiff HarmonyOS application.
#
#  Usage: ./BuildHarmonyOS.sh [debug|release] [run]
#
#  debug    (default) Debug-signed HAP for local install and testing
#           (debug signing config "default" in build-profile.json5).
#  release  Release-signed HAP and APP package for AppGallery upload
#           (release signing config "release"; requires the AGC release
#           certificate and profile).
#  run      (debug only) after building, install the HAP on this computer
#           (the local HarmonyOS machine, not a connected device) and
#           start the application, like Run in DevEco Studio (Shift+F10).
#           Short form: ./BuildHarmonyOS.sh run
#           Requires wireless debugging enabled once:
#           Settings -> System -> Developer options -> Wireless debugging
#
#  Examples:
#    ./BuildHarmonyOS.sh              build the debug HAP only
#    ./BuildHarmonyOS.sh debug        build the debug HAP only
#    ./BuildHarmonyOS.sh debug run    build, install and launch (Shift+F10)
#    ./BuildHarmonyOS.sh release      build the release HAP and APP
#
#  Artifacts:
#    debug:   entry/build/default/outputs/default/entry-default-signed.hap
#    release: entry/build/release/outputs/default/entry-default-signed.hap
#             build/outputs/release/vsdiff-release-signed.app

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
APP_DIR=$SCRIPT_DIR

if [ "$1" = "run" ]; then
	MODE=debug
	ACTION=run
else
	MODE=${1:-debug}
	ACTION=${2:-build}
fi

cd "$APP_DIR" || exit 1

case "$MODE" in
debug)
	if [ "$ACTION" != "build" ] && [ "$ACTION" != "run" ]; then
		echo "Unknown action: $ACTION"
		echo "Usage: $0 [debug|release] [run]"
		exit 1
	fi
	devecocli build || exit 1
	HAP=$APP_DIR/entry/build/default/outputs/default/entry-default-signed.hap
	if [ ! -f "$HAP" ]; then
		echo "Build failed: $HAP not found"
		exit 1
	fi
	echo "Debug HAP: $HAP"
	if [ "$ACTION" = "run" ]; then
		devecocli run --skip-build || {
			echo
			echo "Failed to run on this computer."
			echo "Check that wireless debugging is enabled and this machine is the"
			echo "only connected device (see: devecocli device list):"
			echo "  Settings -> System -> Developer options -> Wireless debugging"
			exit 1
		}
	else
		echo "Run it on this computer with: ./BuildHarmonyOS.sh run"
	fi
	;;
release)
	if [ "$ACTION" = "run" ]; then
		echo "'run' is only supported for debug builds"
		echo "(release packages are signed for AppGallery and cannot be installed locally)"
		exit 1
	fi
	devecocli build --product release --build-mode release || exit 1
	HAP=$APP_DIR/entry/build/release/outputs/default/entry-default-signed.hap
	APP=$APP_DIR/build/outputs/release/vsdiff-release-signed.app
	if [ ! -f "$HAP" ] || [ ! -f "$APP" ]; then
		echo "Build failed: expected artifacts not found"
		exit 1
	fi
	echo "Release HAP: $HAP"
	echo "Release APP (for AppGallery): $APP"
	;;
*)
	echo "Usage: $0 [debug|release] [run]"
	echo "  debug    debug-signed HAP for local testing (default)"
	echo "  release  release-signed HAP and APP for AppGallery upload"
	echo "  run      with debug: build, then install and launch on this computer"
	exit 1
	;;
esac
