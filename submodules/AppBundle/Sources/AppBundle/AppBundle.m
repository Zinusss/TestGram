#import <AppBundle/AppBundle.h>
#import <dlfcn.h>
#import <stdatomic.h>
#import <os/lock.h> // GHOST: icon packs (the table's lock)

@interface GGAppBundleAnchor : NSObject
@end

@implementation GGAppBundleAnchor
@end

// GHOST: icon packs — see GGAppBundleSetImageOverrides in AppBundle.h. While no pack is enabled a
// lookup is one atomic load of a flag. Otherwise a reader takes a strong reference to the current
// immutable table under an unfair lock (held for a retain only) and looks it up outside the lock;
// the writer swaps the table under the same lock. A replaced table is freed once its last reader is
// done — the old code kept every table it had ever published (up to ~400 images each) alive forever.
static atomic_bool ggHasImageOverrides = false;
static os_unfair_lock ggImageOverridesLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary<NSString *, UIImage *> *ggImageOverrides = nil;

static NSCache<NSString *, id> * _Nonnull ggGetLookupCache(void) {
    static NSCache<NSString *, id> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 1500;
    });
    return cache;
}

// GHOST: icon packs — swaps the published table, returns the replaced one.
static NSDictionary<NSString *, UIImage *> * _Nullable ggSwapImageOverrides(NSDictionary<NSString *, UIImage *> * _Nullable table) {
    os_unfair_lock_lock(&ggImageOverridesLock);
    NSDictionary *previous = ggImageOverrides;
    ggImageOverrides = table;
    atomic_store_explicit(&ggHasImageOverrides, table != nil, memory_order_release);
    os_unfair_lock_unlock(&ggImageOverridesLock);
    return previous;
}

void GGAppBundleSetImageOverrides(NSDictionary<NSString *, UIImage *> * _Nullable overrides) {
    NSDictionary *table = overrides.count != 0 ? [overrides copy] : nil;
    // GHOST: the replaced table is released here, outside the lock (or later, by the last reader holding it).
    (void)ggSwapImageOverrides(table);
    [ggGetLookupCache() removeAllObjects];
}

// GHOST: icon packs — the current table, retained for the caller; nil while no pack is enabled.
static NSDictionary<NSString *, UIImage *> * _Nullable ggCurrentImageOverrides(void) {
    if (!atomic_load_explicit(&ggHasImageOverrides, memory_order_acquire)) {
        return nil;
    }
    NSDictionary *table = nil;
    os_unfair_lock_lock(&ggImageOverridesLock); // GHOST: held for a retain only
    table = ggImageOverrides;
    os_unfair_lock_unlock(&ggImageOverridesLock);
    return table;
}

static BOOL ggBundleIsHostApp(NSBundle * _Nullable bundle, BOOL requireHostMarkers) {
    if (bundle == nil) {
        return NO;
    }
    if ([bundle pathForResource:@"Assets" ofType:@"car"] == nil) {
        return NO;
    }
    if (!requireHostMarkers) {
        return YES;
    }
    return [bundle pathForResource:@"PresentationStrings" ofType:@"data"] != nil ||
           [bundle pathForResource:@"PhoneCountries" ofType:@"txt"] != nil;
}

static NSBundle * _Nullable ggResolveAppBundleFromURL(NSURL * _Nullable startURL, BOOL requireHostMarkers, BOOL allowDirectDir) {
    if (startURL == nil) {
        return nil;
    }
    NSURL *current = [startURL URLByStandardizingPath];
    for (int depth = 0; depth < 6 && current != nil; depth++) {
        NSString *ext = [[current pathExtension] lowercaseString];
        if ([ext isEqualToString:@"app"] || (allowDirectDir && ext.length == 0)) {
            NSBundle *candidate = [NSBundle bundleWithURL:current];
            if (ggBundleIsHostApp(candidate, requireHostMarkers)) {
                return candidate;
            }
        }
        NSURL *parent = [current URLByDeletingLastPathComponent];
        if (parent == nil || [parent isEqual:current]) {
            break;
        }
        current = parent;
    }
    return nil;
}

static NSBundle * _Nullable ggGetSelfBundle(void) {
    static NSBundle *selfBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        selfBundle = [NSBundle bundleForClass:[GGAppBundleAnchor class]];
    });
    return selfBundle;
}

NSBundle * _Nonnull getAppBundle() {
    static NSBundle *appBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSBundle *resolved = nil;
        
        // 1. Walk up from the loaded image path containing AppBundle (works in LiveContainer / dynamic frameworks)
        Dl_info dlInfo = {0};
        if (dladdr((const void *)&getAppBundle, &dlInfo) != 0 && dlInfo.dli_fname != NULL) {
            NSURL *binaryURL = [NSURL fileURLWithFileSystemRepresentation:dlInfo.dli_fname isDirectory:NO relativeToURL:nil];
            resolved = ggResolveAppBundleFromURL(binaryURL, YES, YES);
        }
        
        // 2. Walk up from GGAppBundleAnchor's bundle to the enclosing .app
        NSBundle *selfBundle = ggGetSelfBundle();
        if (resolved == nil && selfBundle != nil) {
            resolved = ggResolveAppBundleFromURL(selfBundle.bundleURL, YES, YES);
        }
        
        // 3. Inspect [NSBundle mainBundle] (unwrapping .appex / .framework / .Frameworks) with host markers
        NSBundle *mainBundle = [NSBundle mainBundle];
        if (resolved == nil && mainBundle != nil) {
            resolved = ggResolveAppBundleFromURL(mainBundle.bundleURL, YES, NO);
        }
        
        // 4. Retry resolving without strict host markers (e.g. unit test harnesses with only Assets.car)
        if (resolved == nil && dlInfo.dli_fname != NULL) {
            NSURL *binaryURL = [NSURL fileURLWithFileSystemRepresentation:dlInfo.dli_fname isDirectory:NO relativeToURL:nil];
            resolved = ggResolveAppBundleFromURL(binaryURL, NO, YES);
        }
        if (resolved == nil && selfBundle != nil) {
            resolved = ggResolveAppBundleFromURL(selfBundle.bundleURL, NO, YES);
        }
        if (resolved == nil && mainBundle != nil) {
            resolved = ggResolveAppBundleFromURL(mainBundle.bundleURL, NO, YES);
        }
        
        // 5. One-time scan of loaded bundles
        if (resolved == nil) {
            for (NSBundle *b in [NSBundle allBundles]) {
                if (ggBundleIsHostApp(b, YES)) {
                    resolved = b;
                    break;
                }
            }
            if (resolved == nil) {
                for (NSBundle *b in [NSBundle allBundles]) {
                    NSString *ext = [[b.bundleURL pathExtension] lowercaseString];
                    if (![ext isEqualToString:@"bundle"] && ![ext isEqualToString:@"appex"] && ggBundleIsHostApp(b, NO)) {
                        resolved = b;
                        break;
                    }
                }
            }
        }
        
        // 6. Upstream path-extension fallback
        if (resolved == nil) {
            NSBundle *bundle = mainBundle;
            NSString *ext = [bundle.bundleURL pathExtension];
            if ([ext isEqualToString:@"appex"] || [ext isEqualToString:@"framework"]) {
                bundle = [NSBundle bundleWithURL:[[bundle.bundleURL URLByDeletingLastPathComponent] URLByDeletingLastPathComponent]];
            } else if ([ext isEqualToString:@"Frameworks"]) {
                bundle = [NSBundle bundleWithURL:[bundle.bundleURL URLByDeletingLastPathComponent]];
            }
            resolved = bundle ?: mainBundle;
        }
        
        appBundle = resolved ?: [NSBundle mainBundle];
    });
    
    return appBundle;
}

static UIImage * _Nullable ggRasterizeTemplateSymbol(NSString * _Nonnull symbolName) {
    UIImage *sym = [UIImage systemImageNamed:symbolName];
    if (sym == nil) {
        return nil;
    }
    CGSize drawSize = sym.size;
    if (drawSize.width < 1.0 || drawSize.height < 1.0) {
        drawSize = CGSizeMake(20.0, 20.0);
    }
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    format.scale = 0.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:drawSize format:format];
    UIImage *whiteSym = [sym imageWithTintColor:[UIColor whiteColor] renderingMode:UIImageRenderingModeAlwaysOriginal];
    UIImage *rendered = [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull rendererContext) {
        (void)rendererContext;
        [whiteSym drawInRect:CGRectMake(0.0, 0.0, drawSize.width, drawSize.height)];
    }];
    return [rendered imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

static UIImage * _Nullable ggFallbackSystemImage(NSString * _Nonnull bundleImageName) {
    NSString *symbolName = nil;
    if ([bundleImageName containsString:@"AddMember"] || [bundleImageName containsString:@"addcontact"] || [bundleImageName containsString:@"NewContact"] || [bundleImageName containsString:@"AddPerson"]) {
        symbolName = @"person.badge.plus";
    } else if ([bundleImageName containsString:@"InviteActionIcon"] || [bundleImageName containsString:@"Invite"]) {
        symbolName = @"square.and.arrow.up";
    } else if ([bundleImageName containsString:@"CreateGroup"]) {
        symbolName = @"person.2";
    } else if ([bundleImageName containsString:@"CreateChannel"]) {
        symbolName = @"megaphone";
    } else if ([bundleImageName containsString:@"LinkActionIcon"] || [bundleImageName containsString:@"linkIcon"] || [bundleImageName containsString:@"ShareLink"]) {
        symbolName = @"link";
    } else if ([bundleImageName containsString:@"AddBirthday"]) {
        symbolName = @"gift";
    } else if ([bundleImageName containsString:@"SubtitleArrow"] || [bundleImageName containsString:@"InlineTextRightArrow"] || [bundleImageName containsString:@"TextArrowRight"]) {
        symbolName = @"chevron.right";
    } else if ([bundleImageName containsString:@"ExpandingItem"]) {
        symbolName = @"chevron.down";
    } else if ([bundleImageName containsString:@"ToastImprovingVideo"]) {
        symbolName = @"video";
    } else if ([bundleImageName containsString:@"Translate"]) {
        symbolName = @"character.book.closed";
    } else if ([bundleImageName containsString:@"Lock"]) {
        symbolName = @"lock";
    } else if ([bundleImageName containsString:@"CameraGalleryIcon"]) {
        symbolName = @"photo";
    } else if ([bundleImageName containsString:@"CameraFlashIcon"]) {
        symbolName = @"bolt";
    } else if ([bundleImageName containsString:@"ReplyQuoteIcon"] || [bundleImageName containsString:@"Quote"]) {
        symbolName = @"quote.opening";
    } else if ([bundleImageName containsString:@"TextCodeIcon"] || [bundleImageName containsString:@"Code"]) {
        symbolName = @"chevron.left.forwardslash.chevron.right";
    } else if ([bundleImageName containsString:@"Delete"] || [bundleImageName containsString:@"trash"] || [bundleImageName containsString:@"RemoveItem"]) {
        symbolName = @"trash";
    } else if ([bundleImageName containsString:@"Time"] || [bundleImageName containsString:@"Timer"]) {
        symbolName = @"clock";
    } else if ([bundleImageName containsString:@"Ban"]) {
        symbolName = @"nosign";
    } else if ([bundleImageName containsString:@"Tag"]) {
        symbolName = @"tag";
    } else if ([bundleImageName containsString:@"ReadingList"]) {
        symbolName = @"bookmark";
    } else if ([bundleImageName containsString:@"AddItem"] || [bundleImageName containsString:@"AddIcon"]) {
        symbolName = @"plus";
    } else if ([bundleImageName containsString:@"PremiumIcon"]) {
        symbolName = @"star.fill";
    } else if ([bundleImageName containsString:@"QrIcon"]) {
        symbolName = @"qrcode";
    } else if ([bundleImageName containsString:@"NavigationMore"]) {
        symbolName = @"ellipsis";
    } else if ([bundleImageName containsString:@"Back"]) {
        symbolName = @"chevron.backward";
    } else if ([bundleImageName containsString:@"Close"]) {
        symbolName = @"xmark";
    } else if ([bundleImageName containsString:@"Done"]) {
        symbolName = @"checkmark";
    } else if ([bundleImageName containsString:@"Undo"]) {
        symbolName = @"arrow.uturn.backward";
    } else if ([bundleImageName containsString:@"Fill"]) {
        symbolName = @"paintbrush";
    } else if ([bundleImageName containsString:@"Stroke"]) {
        symbolName = @"pencil.tip";
    }
    if (symbolName == nil) {
        return nil;
    }
    return ggRasterizeTemplateSymbol(symbolName);
}

@implementation UIImage (AppBundle)

- (instancetype _Nullable)initWithBundleImageName:(NSString * _Nonnull)bundleImageName {
    if (bundleImageName.length == 0) {
        return nil;
    }
    
    // GHOST: icon packs
    NSDictionary<NSString *, UIImage *> *overrides = ggCurrentImageOverrides();
    if (overrides != nil) {
        UIImage *image = overrides[bundleImageName];
        if (image != nil) {
            return image;
        }
    }
    
    // Fast O(1) in-memory cache lookup
    NSCache<NSString *, id> *cache = ggGetLookupCache();
    id cached = [cache objectForKey:bundleImageName];
    if (cached != nil) {
        if (cached == (id)[NSNull null]) {
            return nil;
        }
        return (UIImage *)cached;
    }
    
    NSBundle *appBundle = getAppBundle();
    NSBundle *selfBundle = ggGetSelfBundle();
    NSBundle *mainBundle = [NSBundle mainBundle];
    UIImage *image = nil;
    
    // 1. Direct lookup in getAppBundle() (where Assets.car resides)
    if (appBundle != nil) {
        image = [UIImage imageNamed:bundleImageName inBundle:appBundle compatibleWithTraitCollection:nil];
    }
    
    // 2. Lookup in AppBundle's enclosing framework/bundle if distinct
    if (image == nil && selfBundle != nil && selfBundle != appBundle) {
        image = [UIImage imageNamed:bundleImageName inBundle:selfBundle compatibleWithTraitCollection:nil];
    }
    
    // 3. Lookup in [NSBundle mainBundle] if distinct
    if (image == nil && mainBundle != nil && mainBundle != appBundle && mainBundle != selfBundle) {
        image = [UIImage imageNamed:bundleImageName inBundle:mainBundle compatibleWithTraitCollection:nil];
    }
    
    // 4. Fallback to imageNamed: directly
    if (image == nil) {
        image = [UIImage imageNamed:bundleImageName];
    }
    
    // 5. Try lastPathComponent within Telegram's own bundles (e.g. "Contact List/AddMemberIcon")
    NSString *lastComponent = [bundleImageName lastPathComponent];
    if (image == nil && lastComponent.length > 0 && ![lastComponent isEqualToString:bundleImageName]) {
        if (appBundle != nil) {
            image = [UIImage imageNamed:lastComponent inBundle:appBundle compatibleWithTraitCollection:nil];
        }
        if (image == nil && selfBundle != nil && selfBundle != appBundle) {
            image = [UIImage imageNamed:lastComponent inBundle:selfBundle compatibleWithTraitCollection:nil];
        }
    }
    
    // 6. Rasterized SF Symbol fallback (always CGImage-backed)
    if (image == nil) {
        image = ggFallbackSystemImage(bundleImageName);
    }
    
    if (image != nil) {
        [cache setObject:image forKey:bundleImageName];
    } else {
        [cache setObject:(id)[NSNull null] forKey:bundleImageName];
    }
    
    return image;
}

@end
