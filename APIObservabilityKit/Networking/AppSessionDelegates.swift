//
//  AppSessionDelegates.swift
//  APIObservabilityKit
//

import Foundation

/// Asks the app's own delegates about logins, certificates and redirects, in the order
/// URLSession does. Without an answer from the app, iOS's normal behavior applies.
///
/// Calling the delegates directly is on purpose: handing a login challenge to the
/// URLProtocol client instead makes the app's request hang.
struct AppSessionDelegates {

    typealias ChallengeAnswer = (URLSession.AuthChallengeDisposition, URLCredential?) -> Void

    /// The delegate of one request (`data(for:delegate:)`).
    let task: URLSessionTaskDelegate?
    /// The delegate of the app's session.
    let session: URLSessionDelegate?
    /// The queue the app gave its session. nil = any thread.
    let queue: OperationQueue?

    func redirect(
        _ urlSession: URLSession, _ appTask: URLSessionTask, _ response: HTTPURLResponse,
        to request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let selector = #selector(URLSessionTaskDelegate.urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))
        guard let delegate = taskDelegate(for: selector) else { return completionHandler(request) }
        onAppQueue {
            delegate.urlSession?(
                urlSession, task: appTask, willPerformHTTPRedirection: response,
                newRequest: request, completionHandler: completionHandler
            )
        }
    }

    func answer(
        _ challenge: URLAuthenticationChallenge, _ urlSession: URLSession, _ appTask: URLSessionTask,
        completionHandler: @escaping ChallengeAnswer
    ) {
        let taskSelector = #selector(URLSessionTaskDelegate.urlSession(_:task:didReceive:completionHandler:))
        let sessionSelector = #selector(URLSessionDelegate.urlSession(_:didReceive:completionHandler:))

        let isAnsweredByTask = task?.responds(to: taskSelector) == true
        if !isAnsweredByTask, Self.isSessionWide(challenge), let session, session.responds(to: sessionSelector) {
            onAppQueue { session.urlSession?(urlSession, didReceive: challenge, completionHandler: completionHandler) }
        } else if let delegate = taskDelegate(for: taskSelector) {
            onAppQueue {
                delegate.urlSession?(urlSession, task: appTask, didReceive: challenge, completionHandler: completionHandler)
            }
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    /// The request's delegate if it has the method, else the session's.
    private func taskDelegate(for selector: Selector) -> URLSessionTaskDelegate? {
        [task, session as? URLSessionTaskDelegate].compactMap { $0 }.first { $0.responds(to: selector) }
    }

    /// Challenges about the connection. iOS never asks the session-wide method about others (e.g. Basic).
    private static func isSessionWide(_ challenge: URLAuthenticationChallenge) -> Bool {
        [
            NSURLAuthenticationMethodServerTrust, NSURLAuthenticationMethodClientCertificate,
            NSURLAuthenticationMethodNTLM, NSURLAuthenticationMethodNegotiate,
        ].contains(challenge.protectionSpace.authenticationMethod)
    }

    private func onAppQueue(_ call: @escaping () -> Void) {
        if let queue { queue.addOperation(call) } else { call() }
    }
}
