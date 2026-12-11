#include "Test.h"
#include <stdint.h>
#include <stdio.h>

// Every small object tag must map to its own class, including the highest
// one.  On 64-bit platforms, tag 4 is registered by NSTinyString in Test.m.

static uintptr_t payload(id self, SEL _cmd)
{
	return ((uintptr_t)self) >> OBJC_SMALL_OBJECT_SHIFT;
}

int main(void)
{
	SEL sel = sel_registerName("payload");
	for (uintptr_t tag = 1 ; tag <= OBJC_SMALL_OBJECT_MASK ; tag++)
	{
		if (tag == 4)
		{
			continue;
		}
		char name[32];
		snprintf(name, sizeof(name), "SmallObjectTag%d", (int)tag);
		Class cls = objc_allocateClassPair([Test class], name, 0);
		class_addMethod(cls, sel, (IMP)payload, "Q@:");
		objc_registerClassPair(cls);
		assert(objc_registerSmallObjectClass_np(cls, tag));

		id obj = (id)(uintptr_t)((42 << OBJC_SMALL_OBJECT_SHIFT) | tag);
		assert(object_getClass(obj) == cls);
#ifdef __GNUSTEP_MSGSEND__
		assert(((uintptr_t(*)(id, SEL))objc_msgSend)(obj, sel) == 42);
#endif
		assert(((uintptr_t(*)(id, SEL))objc_msg_lookup(obj, sel))(obj, sel) == 42);
		assert(class_createInstance(cls, 0) == (id)tag);
	}
	if (sizeof(void*) == 8)
	{
		assert(class_createInstance(objc_getClass("NSTinyString"), 0) == (id)4);
	}
	return 0;
}
