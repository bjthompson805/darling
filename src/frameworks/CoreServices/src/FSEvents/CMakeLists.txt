set(DYLIB_COMPAT_VERSION "1.0.0")
set(DYLIB_CURRENT_VERSION "1239.200.12")

set(SUBFRAMEWORK_VERSION "A")

generate_sdk_subframework(FSEvents
	BASE_PATH ${coreservices_sdk_path}
	VERSION ${SUBFRAMEWORK_VERSION}
	HEADER "../../include/FSEvents"
)

set(fsevents_sources FSEvents.m FSEventsImpl.m)
if (DARLING_NATIVE_KERNEL)
	# No Linux inotify: native_inotify.c gives FSEventsImpl.m the same interface on kqueue.
	list(APPEND fsevents_sources native_inotify.c)
endif()

add_framework(FSEvents
	FAT
	CURRENT_VERSION
	VERSION ${SUBFRAMEWORK_VERSION}
	PARENT "CoreServices"
	SOURCES
		${fsevents_sources}
	DEPENDENCIES
		CoreFoundation
		Foundation
		system
)

# fseventsd watches whole file systems with Linux fanotify. Nothing starts it (no launchd plist)
# and the framework does not talk to it (event ids are per process, FSEvents.m), so a native
# kernel build, which has no fanotify, does not build it.
if (NOT DARLING_NATIVE_KERNEL)
	add_darling_executable(fseventsd fseventsd.m)
	target_link_libraries(fseventsd system Foundation CarbonCore)

	install(TARGETS fseventsd DESTINATION libexec/darling/usr/sbin)
	include(setcap)
	setcap(libexec/darling/usr/sbin/fseventsd "cap_sys_admin+ep")
endif()
