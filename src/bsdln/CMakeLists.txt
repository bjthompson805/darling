project(bsdln)

add_executable(bsdln
	ln.c
)
# Bionic and FreeBSD have strlcpy() in libc and no libbsd
if (NOT DARLING_ANDROID_HOST AND NOT CMAKE_HOST_SYSTEM_NAME STREQUAL "FreeBSD")
	target_link_libraries(bsdln bsd)
endif()
