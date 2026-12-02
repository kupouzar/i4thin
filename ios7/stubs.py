# Link stubs: the SDK here has no device arm64 libraries, and only these names are needed.
import sys
def tbd(name,install,symbols,classes=()):
    q=lambda l:', '.join("'%s'"%s for s in [0] for s in l)
    text="--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-ios ]\ninstall-name: '%s'\ncurrent-version: 1\nexports:\n  - targets: [ arm64-ios ]\n    symbols: [ %s ]\n"%(install,q(symbols))
    if classes:text+="    objc-classes: [ %s ]\n"%q(classes)
    open(sys.argv[1]+'/'+name+'.tbd','w').write(text+'...\n')
tbd('UIKit','/System/Library/Frameworks/UIKit.framework/UIKit',['_UIApplicationMain'],['UIColor','UIResponder','UIScreen','UIViewController','UIWindow'])
tbd('Foundation','/System/Library/Frameworks/Foundation.framework/Foundation',['_NSSelectorFromString'])
tbd('CoreFoundation','/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',['___CFConstantStringClassReference'])
tbd('objc','/usr/lib/libobjc.A.dylib',['_objc_alloc','_objc_alloc_init','_objc_autoreleasePoolPop','_objc_autoreleasePoolPush','_objc_msgSend','_objc_release','_objc_retain','_objc_retainAutoreleasedReturnValue','_objc_storeStrong','__objc_empty_cache'],['NSObject'])
tbd('System','/usr/lib/libSystem.B.dylib',['__NSConcreteGlobalBlock','__NSConcreteStackBlock','__dispatch_main_q','_dispatch_after','_dispatch_time','_exit','_notify_post','dyld_stub_binder'])
