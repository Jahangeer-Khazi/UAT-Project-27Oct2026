@isTest
private class DocuSignPackCleanupJobTest {

    private static final String ENVELOPE_ID = '0ade2791-774f-8cbe-819a-5d5b13ca05be';

    @testSetup
    static void makeData() {
        Id rtId = Schema.SObjectType.Case.getRecordTypeInfosByDeveloperName().get('LoanFinanceServiceRequest').getRecordTypeId();
        Account acc = (Account) TestDataFactory.createSObject(
            new Account(CIF__pc = '123456', CustomerStatus__c = null, Subscription_Model__pc = 'ila',
                        Archived__pc = false, Region_Flag__pc = 'Bahrain'),
            'TestFactoryDefaults.AccountDefaults', true);
        acc = [SELECT Id, PersonContactId FROM Account WHERE Id = :acc.Id];
        TestDataFactory.createSObject(
            new Case(RecordTypeId = rtId, ContactId = acc.PersonContactId, AccountId = acc.Id, Case_Model__c = 'ila'),
            'TestFactoryDefaults.CaseDefaults', true);
    }

    private static Case getCase() {
        return [SELECT Id FROM Case LIMIT 1];
    }

    // Creates a file the same way DocuSignPackDownloadJob does (user library), or attached to a record.
    private static Id createFile(String title, String extension, Id attachTo) {
        ContentVersion cv = new ContentVersion(
            Title        = title,
            PathOnClient = title + '.' + extension,
            VersionData  = Blob.valueOf('%PDF-1.4 test')
        );
        if (attachTo != null) {
            cv.FirstPublishLocationId = attachTo;
        }
        insert cv;
        return [SELECT ContentDocumentId FROM ContentVersion WHERE Id = :cv.Id].ContentDocumentId;
    }

    private static Integer countDocs(Id docId) {
        return [SELECT COUNT() FROM ContentDocument WHERE Id = :docId];
    }

    private static void runCleanup(Id docId) {
        Test.startTest();
        System.enqueueJob(new DocuSignPackCleanupJob(docId, getCase().Id));
        Test.stopTest();
    }

    @isTest
    static void deletesTheDownloadedPack() {
        Id docId = createFile(DocuSignPackDownloadJob.FILE_TITLE_PREFIX + ENVELOPE_ID + ' - 2026-12-08 10-00-00', 'pdf', null);
        runCleanup(docId);
        System.assertEquals(0, countDocs(docId), 'The downloaded pack should be deleted');
    }

    @isTest
    static void keepsFileWithAnotherTitle() {
        Id docId = createFile('BH2310061-ila_buraq_Manager\'s_Cheque', 'pdf', null);
        runCleanup(docId);
        System.assertEquals(1, countDocs(docId), 'Only loan pack files may be deleted');
    }

    @isTest
    static void keepsPackThatIsNotPdf() {
        Id docId = createFile(DocuSignPackDownloadJob.FILE_TITLE_PREFIX + ENVELOPE_ID, 'txt', null);
        runCleanup(docId);
        System.assertEquals(1, countDocs(docId), 'Only PDF files may be deleted');
    }

    @isTest
    static void keepsPackAttachedToARecord() {
        Id docId = createFile(DocuSignPackDownloadJob.FILE_TITLE_PREFIX + ENVELOPE_ID, 'pdf', getCase().Id);
        runCleanup(docId);
        System.assertEquals(1, countDocs(docId), 'A pack attached to a record (e.g. the Case) must be kept');
    }

    @isTest
    static void otherFilesAreNotTouched() {
        Id packId  = createFile(DocuSignPackDownloadJob.FILE_TITLE_PREFIX + ENVELOPE_ID + ' - 1', 'pdf', null);
        Id otherId = createFile(DocuSignPackDownloadJob.FILE_TITLE_PREFIX + ENVELOPE_ID + ' - 2', 'pdf', null);
        runCleanup(packId);
        System.assertEquals(0, countDocs(packId), 'The given pack should be deleted');
        System.assertEquals(1, countDocs(otherId), 'Another pack with the same prefix must not be deleted');
    }

    @isTest
    static void nullIdDeletesNothing() {
        System.assertEquals(false, DocuSignPackCleanupJob.isDownloadedPack(null));
    }
}
