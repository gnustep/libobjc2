#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <assert.h>
#include "objc/runtime.h"
#include "objc/objc-arc.h"
#include "nsobject.h"
#include "spinlock.h"
#include "class.h"
#include "dtable.h"
#include "selector.h"
#include "lock.h"
#include "gc_ops.h"
#include "helpers.hh"

/**
 * A single associative reference.  Contains the key, value, and association
 * policy.
 */
struct reference
{
	/**
	 * The key used for identifying this object.  Opaque pointer, should be set
	 * to 0 when this slot is unused.
	 */
	const void *key;
	/**
	 * The associated object.  Note, if the policy is assign then this may be
	 * some other type of pointer...
	 */
	void *object;
	/**
	 * Association policy.
	 */
	uintptr_t policy;
};

#define REFERENCE_LIST_SIZE 10

/**
 * Linked list of references associated with an object.  We assume that there
 * won't be very many, so we don't bother with a proper hash table, and just
 * iterate over a list.
 */
struct reference_list
{
	/**
	 * Next group of references.  This is only ever used if we have more than
	 * 10 references associated with an object, which seems highly unlikely.
	 */
	struct reference_list *next;
	/**
	 * Mutex.  Only set for the first reference list in a chain.  Used for
	 * @synchronize().
	 */
	mutex_t lock;
	/**
	 * Array of references.
	 */
	struct reference list[REFERENCE_LIST_SIZE];
};
enum
{
	OBJC_ASSOCIATION_ATOMIC = 0x300,
};

static BOOL isAtomic(uintptr_t policy)
{
	return (policy & OBJC_ASSOCIATION_ATOMIC) == OBJC_ASSOCIATION_ATOMIC;
}

/**
 * Footer for classes that are used for associated objects.
 */
struct AssociatedObjectFooter
{
	/**
	 * Back pointer for turning the sibling list into a doubly linked list.
	 * This allows O(1) removal.
	 */
	Class sibling_previous;
	/**
	 * Reference list.
	 */
	reference_list references;
};

/**
 * Returns the footer for the class.  The class must be a hidden class.
 */
static AssociatedObjectFooter *associatedObjectClassFooter(Class cls)
{
	assert(objc_test_class_flag(cls, objc_class_flag_assoc_class));
	return reinterpret_cast<AssociatedObjectFooter *>(object_getIndexedIvars(reinterpret_cast<id>(cls)));
}

static struct reference* findReference(struct reference_list *list, const void *key)
{
	while (list)
	{
		for (int i=0 ; i<REFERENCE_LIST_SIZE ; i++)
		{
			if (list->list[i].key == key)
			{
				return &list->list[i];
			}
		}
		list = list->next;
	}
	return NULL;
}

static struct reference* findReferenceLocked(struct reference_list *list, const void *key) {
	auto lock = acquire_locks_for_pointers(list);
	return findReference(list, key);
}

static void cleanupReferenceList(struct reference_list *list)
{
	if (NULL == list) { return; }

	cleanupReferenceList(list->next);

	for (int i=0 ; i<REFERENCE_LIST_SIZE ; i++)
	{
		struct reference *r = &list->list[i];
		if (0 != r->key)
		{
			r->key = 0;
			if (OBJC_ASSOCIATION_ASSIGN != r->policy)
			{
				// Full barrier - ensure that we've zero'd the key before doing
				// this!
				__sync_synchronize();
				objc_release((id)r->object);
			}
			r->object = 0;
			r->policy = 0;
		}
	}
}

static void freeReferenceList(struct reference_list *l)
{
	if (NULL == l) { return; }
	freeReferenceList(l->next);
	free(l);
}

static void setReference(struct reference_list *list,
                         const void *key,
                         void *obj,
                         uintptr_t policy)
{
	switch (policy)
	{
		// Ignore any unknown association policies
		default: return;
		case OBJC_ASSOCIATION_COPY_NONATOMIC:
		case OBJC_ASSOCIATION_COPY:
			obj = [(id)obj copy];
			break;
		case OBJC_ASSOCIATION_RETAIN_NONATOMIC:
		case OBJC_ASSOCIATION_RETAIN:
			obj = objc_retain((id)obj);
		case OBJC_ASSOCIATION_ASSIGN:
			break;
	}
	// While inserting into the list, we need to lock it temporarily.
	struct reference *r;
	{
		auto lock = acquire_locks_for_pointers(list);
		r = findReference(list, key);
		// If there's an existing reference, then we can update it, otherwise we
		// have to install a new one
		if (NULL == r)
		{
			// Search for an unused slot
			r = findReference(list, 0);
			if (NULL == r)
			{
				struct reference_list *l = list;

				while (NULL != l->next) { l = l->next; }

				l->next = allocate_zeroed<struct reference_list>();
				r = &l->next->list[0];
			}
			r->key = key;
		}
	}
	// Now we only need to lock if the old or new property is atomic
	BOOL needLock = isAtomic(r->policy) || isAtomic(policy);
	ThinLock *lock;
	if (needLock)
	{
		lock = lock_for_pointer(r);
		lock->lock();
	}
	@try
	{
		if (OBJC_ASSOCIATION_ASSIGN != r->policy)
		{
			objc_release((id)r->object);
		}
	}
	@finally
	{
		r->policy = policy;
		r->object = obj;
	}
	if (needLock)
	{
		lock->unlock();
	}
}

static void deallocHiddenClass(id obj, SEL _cmd);

static inline Class findHiddenClass(id obj)
{
	Class cls = obj->isa;
	while (Nil != cls && 
	       !objc_test_class_flag(cls, objc_class_flag_assoc_class))
	{
		cls = class_getSuperclass(cls);
	}
	return cls;
}

static Class allocateHiddenClass(Class superclass)
{
	struct objc_class *newClass =
		allocate_zeroed<struct objc_class>(sizeof(AssociatedObjectFooter));

	if (Nil == newClass) { return Nil; }

	// Set up the new class
	newClass->isa = superclass->isa;
	newClass->name = superclass->name;
	// Uncomment this for debugging: it makes it easier to track which hidden
	// class is which
	// static int count;
	//asprintf(&newClass->name, "%s%d", superclass->name, count++);
	newClass->info = objc_class_flag_resolved | objc_class_flag_user_created |
		objc_class_flag_hidden_class | objc_class_flag_assoc_class;
	newClass->super_class = superclass;
	newClass->dtable = uninstalled_dtable;
	newClass->instance_size = superclass->instance_size;

	// Initialise the lock *before* this is globally reachable via any path.
	// This would ideally belong in `initHiddenClassForObject`, but it's also
	// possible to find the class after this point by traversing the class
	// hierarchy and paths after that may attempt to acquire the lock.
	INIT_LOCK(associatedObjectClassFooter(reinterpret_cast<Class>(newClass))->references.lock);
	LOCK_RUNTIME_FOR_SCOPE();
	class_add_to_parent(reinterpret_cast<Class>(newClass));

	return (Class)newClass;
}

static inline Class initHiddenClassForObject(id obj)
{
	Class hiddenClass = allocateHiddenClass(obj->isa); 
	assert(!class_isMetaClass(obj->isa));
	static SEL cxx_destruct;
	if (NULL == cxx_destruct)
	{
		cxx_destruct = sel_registerName(".cxx_destruct");
	}
	const char *types = sizeof(void*) == 4 ? "v8@0:4" : "v16@0:8";
	class_addMethod(hiddenClass, cxx_destruct,
		(IMP)deallocHiddenClass, types);
	obj->isa = hiddenClass;
	return hiddenClass;
}

static void deallocHiddenClass(id obj, SEL _cmd)
{
	LOCK_RUNTIME_FOR_SCOPE();
	Class hiddenClass = findHiddenClass(obj);
	// After calling [super dealloc], the object will no longer exist.
	// Free the hidden class.
	struct reference_list *list = &associatedObjectClassFooter(hiddenClass)->references;
	DESTROY_LOCK(&list->lock);
	cleanupReferenceList(list);
	freeReferenceList(list->next);
	//fprintf(stderr, "Deallocating dtable %p\n", hiddenClass->dtable);
	free_dtable(hiddenClass->dtable);
	// We shouldn't have any subclasses left at this point
	assert(hiddenClass->subclass_list == 0);
	// Remove the class from the subclass list of its superclass
	class_remove_from_parent(hiddenClass);
	obj->isa = hiddenClass->super_class;
	// Free the introspection structures:
	freeMethodLists(hiddenClass);
	freeIvarLists(hiddenClass);
	// Free the class
	free(hiddenClass);
}

static struct reference_list* referenceListForObject(id object, BOOL create)
{
	if (class_isMetaClass(object->isa))
	{
		Class cls = (Class)object;
		if ((NULL == cls->extra_data) && create)
		{
			struct reference_list *list = allocate_zeroed<struct reference_list>();
			auto guard = acquire_locks_for_pointers(cls);
			if (NULL == cls->extra_data)
			{
				INIT_LOCK(list->lock);
				cls->extra_data = list;
			}
			else
			{
				free(list);
			}
		}
		return cls->extra_data;
	}
	Class hiddenClass = findHiddenClass(object);
	if ((NULL == hiddenClass) && create)
	{
		auto guard = acquire_locks_for_pointers(object);
		hiddenClass = findHiddenClass(object);
		if (NULL == hiddenClass)
		{
			hiddenClass = initHiddenClassForObject(object);
		}
	}
	return hiddenClass ? &associatedObjectClassFooter(hiddenClass)->references : nullptr;
}

void objc_setAssociatedObject(id object,
                              const void *key,
                              id value,
                              objc_AssociationPolicy policy)
{
	if (isSmallObject(object)) { return; }
	struct reference_list *list = referenceListForObject(object, YES);
	setReference(list, key, value, policy);
}

// While nearly identical to the objc_getProperty function, we need to follow
// the association policy of the object. objc_getProperty unconditionally
// retains and autoreleases objects.
static id get_object_from_reference(struct reference *r)
{
	// Now we only need to lock if the property is atomic
        std::unique_lock<ThinLock> g = isAtomic(r->policy) ?
			 std::unique_lock(*lock_for_pointer(r)) : std::unique_lock<ThinLock>();

	// Check if the policy is OBJC_ASSOCIATION_{RETAIN, COPY} or OBJC_ASSOCIATION_{RETAIN, COPY}_NONATOMIC (LSB set)
	// Apple's objc4 retains and autoreleases the object under these policies
	if (r->policy & OBJC_ASSOCIATION_RETAIN_NONATOMIC)
	{
		objc_retainAutorelease((id)r->object);
	}
        return (id)r->object;
}

id objc_getAssociatedObject(id object, const void *key)
{
	if (isSmallObject(object)) { return nil; }
	struct reference_list *list = referenceListForObject(object, NO);
	if (NULL == list) { return nil; }
	struct reference *r = findReferenceLocked(list, key);
	if (NULL != r)
	{
		return get_object_from_reference(r);
	}
	if (class_isMetaClass(object->isa))
	{
		return nil;
	}
	Class cls = object->isa;
	while (Nil != cls)
	{
		while (Nil != cls && 
			   !objc_test_class_flag(cls, objc_class_flag_assoc_class))
		{
			cls = class_getSuperclass(cls);
		}
		if (Nil != cls)
		{
			struct reference_list *next_list = &associatedObjectClassFooter(cls)->references;
			if (list != next_list)
			{
				list = next_list;
				struct reference *r = findReferenceLocked(list, key);
				if (NULL != r)
				{
					return get_object_from_reference(r);
				}
			}
			cls = class_getSuperclass(cls);
		}
	}
	return nil;
}


void objc_removeAssociatedObjects(id object)
{
	if (isSmallObject(object)) { return; }
	cleanupReferenceList(referenceListForObject(object, NO));
}

OBJC_PUBLIC
int objc_sync_enter(id object)
{
	if ((object == 0) || isSmallObject(object)) { return 0; }
	struct reference_list *list = referenceListForObject(object, YES);
	LOCK(&list->lock);
	return 0;
}

OBJC_PUBLIC
int objc_sync_exit(id object)
{
	if ((object == 0) || isSmallObject(object)) { return 0; }
	struct reference_list *list = referenceListForObject(object, NO);
	if (NULL != list)
	{
		UNLOCK(&list->lock);
		return 0;
	}
	return 1;
}

static Class hiddenClassForObject(id object)
{
	if (isSmallObject(object)) { return nil; }
	if (class_isMetaClass(object->isa))
	{
		return object->isa;
	}
	Class hiddenClass = findHiddenClass(object);
	if (NULL == hiddenClass)
	{
		auto guard = acquire_locks_for_pointers(object);
		hiddenClass = findHiddenClass(object);
		if (NULL == hiddenClass)
		{
			hiddenClass = initHiddenClassForObject(object);
		}
	}
	return hiddenClass;
}

BOOL object_addMethod_np(id object, SEL name, IMP imp, const char *types)
{
	return class_addMethod(hiddenClassForObject(object), name, imp, types);
}

IMP object_replaceMethod_np(id object, SEL name, IMP imp, const char *types)
{
	return class_replaceMethod(hiddenClassForObject(object), name, imp, types);
}
static char prototypeKey;

id object_clone_np(id object)
{
	if (isSmallObject(object)) { return object; }
	// Make sure that the prototype has a hidden class, so that methods added
	// to it will appear in the clone.
	referenceListForObject(object, YES);
	id newInstance = class_createInstance(object->isa, 0);
	Class hiddenClass = initHiddenClassForObject(newInstance);
	objc_setAssociatedObject(newInstance, &prototypeKey, object,
			OBJC_ASSOCIATION_RETAIN_NONATOMIC);
	return newInstance;
}

id object_getPrototype_np(id object)
{
	return objc_getAssociatedObject(object, &prototypeKey);
}

Class object_setClass(id object, Class cls)
{
	if (object == nil)
	{
		return Nil;
	}
	// If this is a small object, then don't set its class.
	if (isSmallObject(object))
	{
		return classForObject(object);
	}
	auto guard = acquire_locks_for_pointers(object);
	LOCK_RUNTIME_FOR_SCOPE();
	Class oldClass =  object->isa;
	// If this object has a hidden class, then we are not going to change the
	// isa pointer.  Instead, we are going to pivot the superclass of that
	// hidden class to the new superclass.  This is more complex because it
	// requires updating the list is subclasses of the parent and then
	// recomputing our dtable.
	if (Class hiddenClass = findHiddenClass(object))
	{
		oldClass = class_setSuperclass(hiddenClass, cls);
	}
	else
	{
		object->isa = cls;
	}
	return oldClass;
}

void class_add_to_parent(Class cls)
{
	Class superclass = cls->super_class;
	Class next = superclass->subclass_list;
	cls->sibling_class = next;
	superclass->subclass_list = cls;
	// If the next element in the list is a hidden class, add the back pointer.
	if (next && objc_test_class_flag(next, objc_class_flag_assoc_class))
	{
		associatedObjectClassFooter(next)->sibling_previous = reinterpret_cast<Class>(cls);
	}
}

void class_remove_from_parent(Class cls)
{
	Class superclass = cls->super_class;
	Class previous = nullptr;
	Class next = cls->sibling_class;
	// If this is an associated-objects class, we have a back pointer, so use it.
	if (cls && objc_test_class_flag(cls, objc_class_flag_assoc_class))
	{
		auto &sibling_previous = associatedObjectClassFooter(cls)->sibling_previous;
		previous = sibling_previous;
		sibling_previous = nullptr;
	}
	else
	{
		for (auto *sub = superclass->subclass_list ; sub != nullptr ; sub = sub->sibling_class)
		{
			if (sub->sibling_class == cls)
			{
				previous = sub;
				break;
			}
		}
	}

	if (previous)
	{
		previous->sibling_class = next;
	}
	else
	{
		superclass->subclass_list = next;
	}

	if (next && objc_test_class_flag(next, objc_class_flag_assoc_class))
	{
		associatedObjectClassFooter(next)->sibling_previous = previous;
	}
}

