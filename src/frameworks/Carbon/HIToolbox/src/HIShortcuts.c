#include <HIToolbox/HIShortcuts.h>
#include <CarbonCore/MacErrors.h>
#include <pthread.h>
#include <stdlib.h>

/* Observed on macOS 26.7.3 and Mac OS X 10.14.4 (identical on both): the values of the three keys are the names of the constants. */
const CFStringRef kHISymbolicHotKeyCode = CFSTR("kHISymbolicHotKeyCode");
const CFStringRef kHISymbolicHotKeyModifiers = CFSTR("kHISymbolicHotKeyModifiers");
const CFStringRef kHISymbolicHotKeyEnabled = CFSTR("kHISymbolicHotKeyEnabled");

/* On macOS the array holds one dictionary for each system-wide shortcut of the keyboard preferences (about 150 on Mac OS X 10.14.4,
   about 230 on 26.7.3), each with the virtual key code and the Carbon modifier mask as CFNumbers and an enabled CFBoolean, and
   the call returns noErr. Darling reserves no system-wide shortcuts (none of those shortcuts is handled by it), so the array is
   empty: a caller that looks for a conflict of a shortcut it is about to register finds none, which is the truth here. A NULL
   output pointer returns paramErr (the call crashes on Mac OS X 10.14.4). Test: hitoolbox_symbolic_hotkeys. */
OSStatus CopySymbolicHotKeys(CFArrayRef *outHotKeyArray)
{
	if (outHotKeyArray == NULL)
		return paramErr;

	*outHotKeyArray = CFArrayCreate(kCFAllocatorDefault, NULL, 0, &kCFTypeArrayCallBacks);
	return *outHotKeyArray != NULL ? noErr : memFullErr;
}

/* The symbolic hotkey mode stack, as CarbonEventsCore.h documents it: PushSymbolicHotKeyMode pushes a request and returns a token,
   PopSymbolicHotKeyMode removes that request wherever it is in the stack, GetSymbolicHotKeyMode returns the request at the top
   (zero when the stack is empty). The requests change no shortcut here, as Darling handles none of the system-wide ones
   (CopySymbolicHotKeys); macOS likewise keeps the stack without changing the shortcuts when access for assistive devices is off.
   The header calls the three not thread safe; they take a lock all the same. */
struct symbolic_hotkey_request
{
	struct symbolic_hotkey_request *below;
	OptionBits mode;
};

static struct symbolic_hotkey_request *symbolic_hotkey_top;
static pthread_mutex_t symbolic_hotkey_lock = PTHREAD_MUTEX_INITIALIZER;

void *PushSymbolicHotKeyMode(OptionBits inOptions)
{
	struct symbolic_hotkey_request *request = malloc(sizeof(*request));

	if (request == NULL)
		return NULL;
	request->mode = inOptions;
	pthread_mutex_lock(&symbolic_hotkey_lock);
	request->below = symbolic_hotkey_top;
	symbolic_hotkey_top = request;
	pthread_mutex_unlock(&symbolic_hotkey_lock);
	return request;
}

void PopSymbolicHotKeyMode(void *inToken)
{
	pthread_mutex_lock(&symbolic_hotkey_lock);
	for (struct symbolic_hotkey_request **link = &symbolic_hotkey_top; *link != NULL; link = &(*link)->below) {
		if (*link == inToken) {
			*link = (*link)->below;
			free(inToken);
			break;
		}
	}
	pthread_mutex_unlock(&symbolic_hotkey_lock);
}

OptionBits GetSymbolicHotKeyMode(void)
{
	OptionBits mode;

	pthread_mutex_lock(&symbolic_hotkey_lock);
	mode = symbolic_hotkey_top != NULL ? symbolic_hotkey_top->mode : kHIHotKeyModeAllEnabled;
	pthread_mutex_unlock(&symbolic_hotkey_lock);
	return mode;
}
