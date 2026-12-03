project(libsimple)

set(libsimple_sources
	src/lock.c
)

# The first inclusion is the Linux build, unless the Linux part isn't built (DARLING_BUILD_LINUX=OFF)
if (DARLING_BUILD_LINUX AND NOT DEFINED libsimple_linux_added)
	set(libsimple_linux_added TRUE PARENT_SCOPE)

	add_library(libsimple_darlingserver STATIC "${libsimple_sources}")

	target_include_directories(libsimple_darlingserver PUBLIC
		include
	)

	target_compile_definitions(libsimple_darlingserver PRIVATE
		LIBSIMPLE_LINUX=1
	)
else()
	add_darling_static_library(libsimple_darling
		FAT
		SOURCES "${libsimple_sources}"
	)

	target_include_directories(libsimple_darling PUBLIC
		include
	)

	target_compile_definitions(libsimple_darling PRIVATE
		LIBSIMPLE_DARLING=1
	)
endif()
