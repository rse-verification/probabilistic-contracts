module Main (main) where

import           ArgParser
import           Benchmark.Benchmark               (runLTLBenchmark,
                                                    runMLTLBenchmark)
import           Benchmark.Database                (createLTLProblemsTable,
                                                    createMLTLProblemsTable)
import           Contracts.Probabilistic
import           Contracts.Refinement.Optimization
import           Contracts.Refinement.Refines
import           Control.Concurrent                (myThreadId, throwTo)
import           Control.Concurrent.Timeout        (timeout)
import           Control.Monad                     (void)
import           Database.SQLite.Simple            (Connection, close, open)
import qualified Generate.ProbContract             as GenProb
import           Parse.LTLParser                   (parseLTLRefinementProblem)
import           Parse.MLTLParser                  (parseMLTLRefinementProblem)
import           Specs.Solvable
import           System.Exit                       (ExitCode (..))
import           System.Posix.Signals              (Handler (..),
                                                    installHandler, sigTERM)

main :: IO ()
main = do
  -- On SIGTERM, stop the way a timeout or Ctrl-C does: by an exception in the
  -- main thread, which kills the external tools that are running and waits
  -- for them before the program exits (exit code 143, as for SIGTERM).
  -- Without this, the program would exit at once and leave them running.
  mainThread <- myThreadId
  void $ installHandler sigTERM (CatchOnce (throwTo mainThread (ExitFailure 143))) Nothing
  args <- parseArgs
  -- matching on args
  case args of
    -- verifying refinement
    Verify l inp timeout opt backend -> case l of
      LTL -> case inp of
        ArgInput str -> do
          let p = parseLTLRefinementProblem str
          verify "portfolio" p timeout opt

        FileInput path -> do
          str <- readFile path
          let p = parseLTLRefinementProblem str
          verify "portfolio" p timeout opt

      MLTL -> case inp of
        ArgInput str -> do
          let p = parseMLTLRefinementProblem str
          verify (mltlSolverName backend) p timeout opt

        FileInput path -> do
          str <- readFile path
          let p = parseMLTLRefinementProblem str
          verify (mltlSolverName backend) p timeout opt

    -- generating problems
    Generate generator -> case generator of
      GenerateLTL comps size atoms common   -> do
        prob <- GenProb.randomRefinementProblemWithLTL common comps size atoms
        putStrLn $ show prob

      GenerateMLTL comps size atoms time common -> do
        prob <- GenProb.randomRefinementProblemWithMLTL common comps size atoms time
        putStrLn $ show prob

    -- benchmarking the algorithm for problems
    Benchmark benchmarker -> case benchmarker of
      BenchmarkerLTL comps size atoms db t common -> do
        conn <- open db
        createLTLProblemsTable conn
        runLTLBenchmark conn common comps size atoms t t
        close conn

      BenchmarkerMLTL comps size atoms maxt db t common backend -> do
        conn <- open db
        createMLTLProblemsTable conn
        runMLTLBenchmark (mltlSolverName backend) conn common comps size atoms maxt t t
        close conn



-- handler for the verify command
verify :: (Show a, Eq a, Solvable a) => String -> RefinementProblem a -> Maybe Integer -> Bool -> IO ()
verify solver p t opt =  case t of
  Nothing -> do
    res <- solve p opt
    handleRes res
  Just secs -> do
    -- on a timeout, the external tools that are running are killed and
    -- waited for before this returns
    res <- timeout (1000000*secs) $ solve p opt
    case res of
      Nothing  -> do
        putStrLn "timeout"
      Just res -> handleRes res

  where handleRes res = case res of
          Left err    -> putStrLn $ "error: " <> show err
          Right False -> putStrLn "unknown"
          Right True  -> putStrLn "true"
        solve p opt = if opt
            then refines' (systemContract p) (componentContracts p)
            else refines solver "z3" (systemContract p) (componentContracts p)
