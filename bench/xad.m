// Runs the XADMaster engine from inside another app's bundle, with no window.
// usage: xad <XADMaster.framework> <archive> <folder>
#import <Foundation/Foundation.h>
#import <dlfcn.h>
@protocol Unarchiver
+ (id<Unarchiver>)simpleUnarchiverForPath:(NSString *)path error:(int *)error;
- (void)setDestination:(NSString *)path;
- (void)setEnclosingDirectoryName:(NSString *)name;
- (void)setAlwaysOverwritesFiles:(BOOL)yes;
- (int)parse;
- (int)unarchive;
@end
int main(int argc, char **argv) {
	@autoreleasepool {
		if (argc != 4) return 2;
		NSString *binary = [@(argv[1]) stringByAppendingPathComponent:@"XADMaster"];
		if (!dlopen(binary.fileSystemRepresentation, RTLD_NOW)) { fprintf(stderr, "%s\n", dlerror()); return 3; }
		int error = 0;
		id<Unarchiver> job = [(Class<Unarchiver>)NSClassFromString(@"XADSimpleUnarchiver") simpleUnarchiverForPath:@(argv[2]) error:&error];
		if (!job) { fprintf(stderr, "open failed: %d\n", error); return 4; }
		[job setDestination:@(argv[3])];
		[job setEnclosingDirectoryName:nil];
		[job setAlwaysOverwritesFiles:YES];
		if ((error = [job parse]) || (error = [job unarchive])) { fprintf(stderr, "failed: %d\n", error); return 5; }
	}
	return 0;
}
