//
//  ForwardingSession.swift
//  APIObservabilityKit
//
//  Sends the app's captured requests to the real server.
//
//      app's URLSession -> APIObservabilityURLProtocol -> ForwardingSession -> server
//
//  One session per app configuration, kept for the whole run. Being a copy of the
//  app's configuration, it uses the app's own cookies, cache and timeouts. Being
//  long-lived, it reuses connections instead of opening one for every request.
//

import Foundation

/// A long-lived URLSession that passes each callback on to the request it belongs to.
final class ForwardingSession: NSObject, @unchecked Sendable {

    /// The app's own session delegate. Weak: the app's URLSession keeps it alive.
    private(set) weak var appDelegate: URLSessionDelegate?
    /// Where the app expects its delegate to be called. nil = any thread.
    let appDelegateQueue: OperationQueue?

    private let configuration: URLSessionConfiguration
    private let lock = NSLock()
    private var loaders: [Int: APIObservabilityURLProtocol] = [:] // Guarded by lock.
    private var session: URLSession? // Guarded by lock.
    private var isRetired = false // Guarded by lock.

    init(
        _ configuration: URLSessionConfiguration,
        delegate: URLSessionDelegate? = nil,
        delegateQueue: OperationQueue? = nil
    ) {
        let copy = configuration.copy() as! URLSessionConfiguration
        // Without this the forwarded request would be captured again, endlessly.
        copy.protocolClasses = []
        self.configuration = copy
        appDelegate = delegate
        appDelegateQueue = delegateQueue
        super.init()
    }

    /// Creates the task for one captured request. The caller resumes it.
    func makeTask(with request: URLRequest, for loader: APIObservabilityURLProtocol) -> URLSessionTask {
        // One lock for all of it: creating a task on an invalidated session is a crash.
        lock.withLock {
            let session = self.session
                ?? URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            self.session = session
            let task = session.dataTask(with: request)
            loaders[task.taskIdentifier] = loader
            return task
        }
    }

    /// The pool no longer needs this session: frees its connections once running requests end.
    func retire() {
        lock.withLock {
            isRetired = true
            closeIfIdle()
        }
    }

    /// Call with the lock held. A later request opens a new session.
    private func closeIfIdle() {
        guard isRetired, loaders.isEmpty else { return }
        session?.finishTasksAndInvalidate()
        session = nil
    }

    private func loader(for task: URLSessionTask) -> APIObservabilityURLProtocol? {
        lock.withLock { loaders[task.taskIdentifier] }
    }
}

extension ForwardingSession: URLSessionDataDelegate {

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        loader(for: dataTask)?.didReceive(response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        loader(for: dataTask)?.didReceive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let loader = lock.withLock {
            let loader = loaders.removeValue(forKey: task.taskIdentifier)
            closeIfIdle()
            return loader
        }
        loader?.didComplete(response: task.response as? HTTPURLResponse, error: error)
    }

    /// The server asked for the body a second time (redirect 307/308, login).
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        needNewBodyStream completionHandler: @escaping (InputStream?) -> Void
    ) {
        completionHandler(loader(for: task)?.makeBodyStream())
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let appTask = loader(for: task)?.task else { return completionHandler(request) }
        appDelegates(of: appTask).redirect(
            session, appTask, response, to: request, completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let appTask = loader(for: task)?.task else { return completionHandler(.performDefaultHandling, nil) }
        appDelegates(of: appTask).answer(challenge, session, appTask, completionHandler: completionHandler)
    }

    private func appDelegates(of appTask: URLSessionTask) -> AppSessionDelegates {
        AppSessionDelegates(task: appTask.delegate, session: appDelegate, queue: appDelegateQueue)
    }
}
