// CloudFront Function (viewer-request) — SPA deep-link routing.
//
// Use this INSTEAD of CustomErrorResponses when the distribution also serves
// /api/* from a backend origin. CustomErrorResponses are distribution-wide, so
// they would rewrite genuine backend 401/403/404 responses into index.html with
// a 200 status, which breaks the auth checks in Login.tsx and Dashboard.tsx.
//
// Runtime is cloudfront-js-2.0 but this is written ES5-safe on purpose.
//
// Deploy:
//   aws cloudfront create-function --name oma-spa-router \
//     --function-config Comment="SPA routing",Runtime=cloudfront-js-2.0 \
//     --function-code fileb://spa-router.js
//   aws cloudfront publish-function --name oma-spa-router --if-match <ETag>
// Then reference the published ARN in the distribution's default behavior as a
// viewer-request FunctionAssociation.

function handler(event) {
    var request = event.request;
    var uri = request.uri;

    // Never touch API traffic — it must reach the backend origin verbatim.
    if (uri.indexOf('/api/') === 0) {
        return request;
    }

    // Anything whose last path segment has no file extension is a client-side
    // route (/login, /survey, /dashboard, ...). Serve the app shell and let
    // react-router resolve it. Requests for real files (/js/x.hash.js,
    // /logoonly.png) fall through untouched.
    var lastSlash = uri.lastIndexOf('/');
    var lastSegment = uri.substring(lastSlash + 1);

    if (lastSegment === '' || lastSegment.indexOf('.') === -1) {
        request.uri = '/index.html';
    }

    return request;
}
