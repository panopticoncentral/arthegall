#import "Socket.h"
#import <curl/curl.h>

static size_t appendBytes(char *bytes, size_t size, size_t count, void *context) {
    NSMutableData *response = (__bridge NSMutableData *)context;
    [response appendBytes:bytes length:size * count];
    return size * count;
}

// libcurl handles HTTP framing (including chunked history) on the private socket.
NSData *AGPost(NSString *socketPath, NSData *body, NSError **error) {
    CURL *curl = curl_easy_init();
    NSMutableData *response = [NSMutableData data];
    char reason[CURL_ERROR_SIZE] = {0};
    CURLcode status = CURLE_FAILED_INIT;
    if (curl) {
        curl_easy_setopt(curl, CURLOPT_URL, "http://localhost/");
        curl_easy_setopt(curl, CURLOPT_PROXY, "");
        curl_easy_setopt(curl, CURLOPT_UNIX_SOCKET_PATH, socketPath.fileSystemRepresentation);
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(curl, CURLOPT_TIMEOUT, 30L);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDS, body.bytes);
        curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body.length);
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, appendBytes);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, (__bridge void *)response);
        curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, reason);
        status = curl_easy_perform(curl);
        curl_easy_cleanup(curl);
    }
    if (status == CURLE_OK) return response;
    if (error) {
        NSString *message = [NSString stringWithUTF8String:reason[0] ? reason : curl_easy_strerror(status)];
        *error = [NSError errorWithDomain:@"Arthegall.Socket" code:status
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return nil;
}
