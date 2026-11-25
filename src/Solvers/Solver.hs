-- | All solvers will return similar results
module Solvers.Solver where
import           Control.Concurrent.Async (wait, withAsync)
import           Control.Exception        (IOException, evaluate, handle, mask,
                                           onException, throwIO, try,
                                           uninterruptibleMask_)
import           Control.Monad            (unless)
import           Data.List                (isInfixOf)
import           GHC.IO.Exception         (IOErrorType (ResourceVanished),
                                           IOException (..))
import           Specs.LTL
import           System.Exit              (ExitCode)
import           System.IO                (Handle, hClose, hGetContents,
                                           hPutStr)
import           System.Posix.Signals     (signalProcess, sigKILL)
import           System.Process

-- | An external solver either completes and returns a bool,
-- fails and returns an error message, or is aborted.
data SolverResult = Completed Bool
                  | Failed String
                  | TimedOut
                  deriving (Eq, Show)

type Solver = Formula -> IO SolverResult


parseOut :: String -> String -> String -> Either String Bool
parseOut sat unsat out
  | unsat `isInfixOf` out = Right False
  | sat `isInfixOf` out = Right True
  | otherwise = Left out

-- | Run an external tool, like 'System.Process.readProcessWithExitCode': give
-- it the input on stdin, and return its exit code, stdout and stderr.
--
-- If the calling thread gets an exception, such as a timeout or a cancel, the
-- tool is killed and waited for before the exception is rethrown. So when the
-- call returns, by result or by exception, the tool is no longer running.
-- (System.Process only sends SIGTERM and waits in the background, so a tool
-- that ignores SIGTERM could outlive the call.) Only this tool is stopped,
-- never other processes with the same name.
readToolWithExitCode :: FilePath -> [String] -> String -> IO (ExitCode, String, String)
readToolWithExitCode cmd args input =
  withTool (proc cmd args) { std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe } $
    \mIn mOut mErr ph -> case (mIn, mOut, mErr) of
      (Just hIn, Just hOut, Just hErr) ->
        -- read stdout and stderr while writing stdin, so that a tool that
        -- writes a lot before reading all its input cannot block
        withAsync (readAll hOut) $ \out -> withAsync (readAll hErr) $ \err -> do
          ignoreVanished $ unless (null input) (hPutStr hIn input)
          ignoreVanished $ hClose hIn
          o <- wait out
          e <- wait err
          code <- waitForProcess ph
          pure (code, o, e)
      _ -> error "readToolWithExitCode: process has no pipes"
  where
    readAll h = do
      s <- hGetContents h
      _ <- evaluate (length s)
      pure s
    -- the tool exited without reading all its input
    ignoreVanished = handle $ \ex -> case ex of
      IOError { ioe_type = ResourceVanished } -> pure ()
      _                                       -> throwIO ex

-- | Start an external tool and run an action with its handles, like
-- 'System.Process.withCreateProcess'. If the action gets an exception, the
-- tool is killed (SIGKILL) and waited for before the exception is rethrown.
withTool :: CreateProcess
         -> (Maybe Handle -> Maybe Handle -> Maybe Handle -> ProcessHandle -> IO r)
         -> IO r
withTool cp action = mask $ \restore -> do
  (mIn, mOut, mErr, ph) <- createProcess cp
  let closeAll = mapM_ (\h -> try (hClose h) :: IO (Either IOException ())) (concatMap (maybe [] pure) [mIn, mOut, mErr])
      stop = do
        -- getPid gives Nothing once the process has been waited for, so this
        -- cannot hit another process that got the same pid
        mPid <- getPid ph
        mapM_ (\pid -> try (signalProcess sigKILL pid) :: IO (Either IOException ())) mPid
        closeAll
        -- after SIGKILL this returns at once; another exception must not
        -- interrupt it and leave the tool unreaped
        _ <- uninterruptibleMask_ (waitForProcess ph)
        pure ()
  result <- restore (action mIn mOut mErr ph) `onException` stop
  closeAll
  pure result
